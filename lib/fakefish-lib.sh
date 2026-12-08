#!/bin/bash
# Shared shell library for every FakeFish provider. Each provider's common.sh sources it:
#   . "${FAKEFISH_LIB:-/opt/fakefish/lib/fakefish-lib.sh}"
# The provider must define:
#   power_status          print On or Off for the real machine, non-zero if it cannot tell
#   hid_sequence TOKEN... send keys (only if BOOT_ONCE_STRATEGY=macro is offered)
# and may define screen_brightness and screen_text (see "Screen checks").
# Everything logs to stderr: status.sh must print nothing but On or Off on stdout.

FAKEFISH_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FAKEFISH_STATE_DIR="${FAKEFISH_STATE_DIR:-/tmp/fakefish}"
FAKEFISH_LOCK_DIR="${FAKEFISH_LOCK_DIR:-$FAKEFISH_STATE_DIR}"
export FAKEFISH_LOCK_DIR
mkdir -p "$FAKEFISH_STATE_DIR" "$FAKEFISH_LOCK_DIR" 2>/dev/null

# Exit code contract with the app: a script that exits FF_AUTH_EXIT says the device rejected
# the caller's user name or password, and FakeFish answers 401. Any other failure exits 1.
FF_AUTH_EXIT=3

log_info()  { echo "INFO: $*" >&2; }
log_error() { echo "ERROR: $*" >&2; }
log_debug() { is_true "${IS_DEBUG:-}" && echo "DEBUG: $*" >&2; return 0; }
is_true()   { case "${1,,}" in 1|true|yes|on) return 0 ;; *) return 1 ;; esac; }
sleep_ms()  { sleep "$(printf '%d.%03d' $(( $1 / 1000 )) $(( $1 % 1000 )))"; }

# wait_for_state On|Off [seconds]: poll the provider's power_status.
wait_for_state() {
  local want=$1 deadline=$((SECONDS + ${2:-30}))
  while (( SECONDS < deadline )); do
    [ "$(power_status 2>/dev/null)" = "$want" ] && return 0
    sleep 2
  done
  log_error "machine did not report $want within ${2:-30}s"
  return 1
}

# ff_lock NAME [seconds]: take an exclusive lock, waiting (not failing) if it is held.
# The lock is released when the script exits.
ff_lock() {
  local file="$FAKEFISH_LOCK_DIR/$(echo "$1" | tr -c 'A-Za-z0-9._-' '_').lock"
  exec {FF_LOCK_FD}>"$file" || return 1
  flock -w "${2:-1800}" "$FF_LOCK_FD" || { log_error "timed out waiting for lock $file"; return 1; }
}

# ---- UniFi PDU outlet (POWER_BACKEND=pdu, or a hard-cut fallback) -------------------------
# Needs UNIFI_URL, an API key, PDU and PDU_OUTLET. The key is given at run time and is never
# part of the image: UNIFI_API_KEY, UNIFI_API_KEY_FILE, or a secret mounted at
# /run/secrets/unifi_api_key. unifi-pdu is a Go program built from cmd/unifi-pdu.
UNIFI_PDU_BIN="${UNIFI_PDU_BIN:-$(dirname "$FAKEFISH_LIB_DIR")/bin/unifi-pdu}"
# unifi-pdu exits 3 when the controller rejects the API key. That key belongs to the instance,
# not to the Redfish caller, so it must not be reported as the caller's bad password (FF_AUTH_EXIT).
#
# The outlet is switched with the instance's key, not with anything the caller sent. So before
# on, off or cycle the caller has to be somebody the device itself accepts: caller_verified
# (below) asks the provider's caller_check. Reading the outlet state needs no login.
pdu() {
  local rc
  case "${1:-}" in
    on|off|cycle) caller_verified || return $? ;;
  esac
  "$UNIFI_PDU_BIN" "$@"; rc=$?
  [ "$rc" -eq "$FF_AUTH_EXIT" ] && rc=1
  return "$rc"
}

# ---- Is the caller allowed to act? ----------------------------------------------------------
# Most actions prove this by themselves: they are calls to the device with the caller's login.
# Actions that use the instance's own means (a PDU outlet) call caller_verified first.
# The provider defines caller_check: one cheap call to the device with the caller's login,
# exit 0 if accepted, FF_AUTH_EXIT if rejected, anything else if the device did not answer.
# A device that hangs off the outlet it controls is unreachable while the outlet is off. For
# that case a fingerprint of the last login the device accepted is kept in the lock folder
# (which outlives the container); a caller that matches it may switch the outlet back on.
# PDU_ALLOW_UNVERIFIED=true lets any caller through when the device does not answer.
caller_verified() {
  [ -n "${_FF_CALLER_OK:-}" ] && return 0
  declare -F caller_check >/dev/null || { log_error "refused: this provider cannot check the caller's login"; return 1; }
  local fp file rc
  fp=$(printf '%s\n%s\n%s' "${BMC_ENDPOINT:-}" "${BMC_USERNAME:-}" "${BMC_PASSWORD:-}" | sha256sum | cut -c1-64)
  file="$FAKEFISH_LOCK_DIR/caller-$(echo "${BMC_ENDPOINT:-}" | tr -c 'A-Za-z0-9._-' '_').ok"
  caller_check; rc=$?
  if [ "$rc" -eq 0 ]; then
    ( umask 177; printf '%s\n' "$fp" > "$file" ) 2>/dev/null
    _FF_CALLER_OK=1; return 0
  fi
  if [ "$rc" -eq "$FF_AUTH_EXIT" ]; then
    log_error "refused: the device rejected the caller's login"
    return "$FF_AUTH_EXIT"
  fi
  if [ "$(cat "$file" 2>/dev/null)" = "$fp" ]; then
    log_info "the device does not answer; the caller matches the last login it accepted"
    _FF_CALLER_OK=1; return 0
  fi
  if is_true "${PDU_ALLOW_UNVERIFIED:-}"; then
    log_info "the device does not answer and PDU_ALLOW_UNVERIFIED is set: caller not checked"
    _FF_CALLER_OK=1; return 0
  fi
  log_error "refused: the device does not answer, so the caller's login cannot be checked (see PDU_ALLOW_UNVERIFIED)"
  return 1
}

# ---- SSH to the device ----------------------------------------------------------------------
# Some providers reach their KVM as root over SSH (ISO copy, frame grab, key macro). The key
# is installed by the image's entrypoint (lib/entrypoint.sh) from the fakefish_ssh_key secret
# or FAKEFISH_SSH_KEY. FF_SSH_TIME_LIMIT=<seconds> puts a time limit on one call.
FF_SSH_KEY="${FF_SSH_KEY:-/opt/fakefish/.ssh/id_fakefish}"
ff_ssh_opts() {
  echo "-i $FF_SSH_KEY -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$FAKEFISH_STATE_DIR/known_hosts"
}
ff_ssh() {
  local host="${BMC_ENDPOINT#*://}"
  [ -r "$FF_SSH_KEY" ] || [ -n "${FF_SSH_BIN:-}" ] || { log_error "no SSH key at $FF_SSH_KEY: provide the fakefish_ssh_key secret"; return 1; }
  # shellcheck disable=SC2046  # the options are a word list on purpose
  ${FF_SSH_TIME_LIMIT:+timeout "$FF_SSH_TIME_LIMIT"} "${FF_SSH_BIN:-ssh}" $(ff_ssh_opts) "${FF_SSH_USER:-root}@${host%%/*}" "$@"
}

# ---- TLS: trust on first use ------------------------------------------------------------------
# Devices and lab servers have self-signed certificates, so there is no CA to check against.
#   TLS_PIN=off  (default) certificates are not checked at all (curl -k), as before.
#   TLS_PIN=auto the first time a host is contacted, the SHA-256 of its certificate's public key
#                is recorded in FAKEFISH_LOCK_DIR (tls-pin-<host>_<port>). From then on a host that
#                presents another key is refused. After a wanted certificate change, delete that
#                one file. The first contact itself is not protected, like SSH's known_hosts.
# Use:  ff_tls "$url" || return 1;  ff_curl <curl options> "$url"
# ff_tls sets FF_TLS (curl options for that URL); ff_curl is curl with them, and explains a
# key that changed. The Go helpers (unifi-pdu, jetkvmctl) read the same files.
FF_TLS=(-k)
ff_tls_pin_file() { # host port
  printf '%s/tls-pin-%s' "$FAKEFISH_LOCK_DIR" "$(printf '%s_%s' "$1" "$2" | tr -c 'A-Za-z0-9._-' '_')"
}
ff_tls_fingerprint() { # host port -> sha256//<base64 of the public key's hash>, the form curl takes
  python3 - "$1" "$2" <<'PY'
import base64, hashlib, ssl, sys
from cryptography import x509
from cryptography.hazmat.primitives import serialization
pem = ssl.get_server_certificate((sys.argv[1], int(sys.argv[2])), timeout=10)
key = x509.load_pem_x509_certificate(pem.encode()).public_key()
der = key.public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
print("sha256//" + base64.b64encode(hashlib.sha256(der).digest()).decode())
PY
}
ff_tls() {
  FF_TLS=(-k); FF_TLS_FILE=""
  case "$1" in https://*) ;; *) return 0 ;; esac
  [ "${TLS_PIN:-off}" = auto ] || return 0
  local hp host port pin
  hp=${1#https://}; hp=${hp%%/*}; hp=${hp%%\?*}; hp=${hp##*@}
  case "$hp" in *:*) host=${hp%:*}; port=${hp##*:} ;; *) host=$hp; port=443 ;; esac
  FF_TLS_FILE=$(ff_tls_pin_file "$host" "$port")
  if [ ! -s "$FF_TLS_FILE" ]; then
    pin=$(ff_tls_fingerprint "$host" "$port" 2>/dev/null) && [ -n "$pin" ] \
      || { log_error "TLS_PIN=auto: could not read the certificate of $host:$port"; return 1; }
    # Two instances may meet a host for the first time together: the first file wins.
    ( umask 177; printf '%s\n' "$pin" > "$FF_TLS_FILE.$$" ) && ln "$FF_TLS_FILE.$$" "$FF_TLS_FILE" 2>/dev/null
    unlink "$FF_TLS_FILE.$$" 2>/dev/null
    [ -s "$FF_TLS_FILE" ] || { log_error "TLS_PIN=auto: cannot write $FF_TLS_FILE"; return 1; }
    log_info "TLS_PIN: first contact with $host:$port, its key is recorded in $FF_TLS_FILE"
  fi
  FF_TLS=(-k --pinnedpubkey "$(cat "$FF_TLS_FILE")")
}
ff_curl() {
  curl "${FF_TLS[@]}" "$@"; local rc=$?
  # 90: the key does not match the pin.
  [ "$rc" -ne 90 ] || log_error "TLS_PIN: the host presents another key than at first contact. If its certificate was replaced on purpose, delete ${FF_TLS_FILE:-its tls-pin file} and try again"
  return "$rc"
}

# ---- What does the server say about an ISO? -------------------------------------------------
# media_head URL sets MEDIA_WANT_SIZE (Content-Length) and MEDIA_WANT_TAG (ETag, else
# Last-Modified); either is empty when the server does not send it. Providers use them to
# decide whether the copy already on the device is still the same file.
media_head() {
  local head
  ff_tls "$1" || return 1
  head=$(ff_curl -sIL --max-time "${MEDIA_HEAD_TIMEOUT:-20}" "$1" | tr -d '\r')
  MEDIA_WANT_SIZE=$(awk 'tolower($1)=="content-length:"{v=$2} END{print v}' <<<"$head")
  MEDIA_WANT_TAG=$(awk 'tolower($1)=="etag:"{e=$0} tolower($1)=="last-modified:"{m=$0} END{print (e != "" ? e : m)}' <<<"$head")
}

# ---- Machines with no power control (POWER_BACKEND=none) ----------------------------------
# STATUS_PROBE says how to guess PowerState:
#   ping:<address>         On if the host answers a ping
#   tcp:<address>:<port>   On if the port accepts a connection (e.g. tcp:192.0.2.10:22)
#   fixed:On | fixed:Off   always that value
probe_status() {
  local p="${STATUS_PROBE:-}"
  case "$p" in
    ping:*) if ping -c1 -W2 "${p#ping:}" >/dev/null 2>&1; then echo On; else echo Off; fi ;;
    tcp:*)  local hp="${p#tcp:}"
            if timeout 3 bash -c "exec 3<>/dev/tcp/${hp%:*}/${hp##*:}" 2>/dev/null; then echo On; else echo Off; fi ;;
    fixed:On|fixed:Off) echo "${p#fixed:}" ;;
    *) log_error "POWER_BACKEND=none needs STATUS_PROBE (ping:<addr>, tcp:<addr>:<port>, fixed:On|Off)"; return 1 ;;
  esac
}
no_power_control() {
  log_error "this machine has no power control (POWER_BACKEND=none): cannot $1. Power it by hand, or configure POWER_BACKEND=pdu."
  return 1
}

# ---- Boot once from the virtual CD ---------------------------------------------------------
# BOOT_ONCE_STRATEGY:
#   passive  do nothing: the firmware boot order has the USB CD first, or the disk is blank
#   macro    press keys in the boot menu right after the next power-on or restart
# Only a real BMC can do a true one-time override; those providers do not use this section.
BOOTONCE_FLAG="$FAKEFISH_STATE_DIR/bootonce-armed"

# Called by bootfromcdonce.sh.
bootonce_request() {
  case "${BOOT_ONCE_STRATEGY:-passive}" in
    passive)
      log_info "boot once (passive): relying on the firmware boot order to pick the virtual CD" ;;
    macro)
      find_boot_macro >/dev/null || return 1
      echo "${BOOT_MODE:-UEFI}" > "$BOOTONCE_FLAG" || return 1
      log_info "boot once (macro): armed; '${BOOT_MACRO:-default}' plays after the next power-on or restart" ;;
    *) log_error "unsupported BOOT_ONCE_STRATEGY '${BOOT_ONCE_STRATEGY}' (passive or macro)"; return 1 ;;
  esac
}

# Called by poweron.sh and restart.sh, only after they really switched the machine on.
bootonce_after_poweron() {
  [ -f "$BOOTONCE_FLAG" ] || return 0
  BOOT_MODE="$(cat "$BOOTONCE_FLAG")"; export BOOT_MODE
  rm -f "$BOOTONCE_FLAG"
  log_info "boot once: playing boot macro '${BOOT_MACRO:-default}' ($BOOT_MODE)"
  # The power action itself worked: a failed macro is logged, not reported as a failed Reset
  # (the caller would retry the power action and cut power to a machine that is booting).
  run_boot_macro || log_error "boot macro failed; the machine is on and will boot its normal device"
  return 0
}

# A macro is named by BOOT_MACRO and is either
#   <name>.sh   a script, sourced with hid_sequence, sleep_ms, wait_for_screen and BOOT_MODE available
#   <name>.env  variables for the built-in sequence below
# looked up in the provider's custom_scripts/macros, then in the shared lib/macros.
find_boot_macro() {
  local name="${BOOT_MACRO:-default}" d
  for d in "${BOOT_MACRO_DIR:-/opt/fakefish/custom_scripts/macros}" "$FAKEFISH_LIB_DIR/macros"; do
    [ -f "$d/$name.sh" ]  && { echo "$d/$name.sh"; return 0; }
    [ -f "$d/$name.env" ] && { echo "$d/$name.env"; return 0; }
  done
  log_error "boot macro '$name' not found (no $name.sh or $name.env)"
  return 1
}

run_boot_macro() {
  local file
  file=$(find_boot_macro) || return 1
  case "$file" in
    *.sh)  ( . "$file" ) ;;
    *.env) . "$file"; boot_macro_play ;;
  esac
}

# The built-in sequence: wait, hammer the key that opens setup or the boot menu, wait for the
# menu, navigate, confirm. Every step is a variable; a profile (.env) or the instance sets them.
# boot_macro_tokens [all|enter|select]: the whole sequence, or one half of it.
boot_macro_tokens() {
  local part=${1:-all} i k out=()
  if [ "$part" != select ]; then
    out+=("wait:${BOOT_MACRO_START_DELAY_MS:-2000}")
    for ((i = 0; i < ${BOOT_MACRO_ENTER_COUNT:-6}; i++)); do
      out+=("${BOOT_MACRO_ENTER_KEY:-KpDelete}" "wait:${BOOT_MACRO_ENTER_INTERVAL_MS:-1500}")
    done
  fi
  if [ "$part" != enter ]; then
    out+=("wait:${BOOT_MACRO_MENU_DELAY_MS:-5000}")
    for k in ${BOOT_MACRO_NAV_KEYS-Left Up Up}; do
      out+=("$k" "wait:${BOOT_MACRO_NAV_INTERVAL_MS:-300}")
    done
    out+=("wait:${BOOT_MACRO_CONFIRM_DELAY_MS:-1000}")
    for k in ${BOOT_MACRO_CONFIRM_KEYS-Enter Enter}; do
      out+=("$k" "wait:${BOOT_MACRO_CONFIRM_INTERVAL_MS:-500}")
    done
  fi
  echo "${out[@]}"
}

# Without a screen check the whole sequence goes out in one call, on timing alone. With
# BOOT_MACRO_MENU_CHECK the macro stops after the enter keys and looks at the screen: the
# navigation keys are only sent once the menu is really there, and never into anything else
# (a machine that booted its disk instead would receive them at a login prompt).
# BOOT_MACRO_RESULT_CHECK looks once more after the confirm keys and fails the macro if the
# expected screen does not appear.
boot_macro_play() {
  if [ -z "${BOOT_MACRO_MENU_CHECK:-}${BOOT_MACRO_RESULT_CHECK:-}" ]; then
    hid_sequence $(boot_macro_tokens)
    return
  fi
  hid_sequence $(boot_macro_tokens enter) || return 1
  if [ -n "${BOOT_MACRO_MENU_CHECK:-}" ]; then
    wait_for_screen "$BOOT_MACRO_MENU_CHECK" "${BOOT_MACRO_MENU_TIMEOUT_MS:-20000}" \
      || { log_error "boot macro: the menu did not appear; no navigation keys were sent"; return 1; }
  fi
  hid_sequence $(boot_macro_tokens select) || return 1
  if [ -n "${BOOT_MACRO_RESULT_CHECK:-}" ]; then
    wait_for_screen "$BOOT_MACRO_RESULT_CHECK" "${BOOT_MACRO_RESULT_TIMEOUT_MS:-60000}" \
      || { log_error "boot macro: the keys were sent but the expected screen did not appear"; return 1; }
  fi
}

# ---- Screen checks --------------------------------------------------------------------------
# A provider that can see the machine's screen defines one or both of
#   screen_brightness   print the mean brightness of the screen, 0 (black) to 255
#   screen_text         print the text on the screen (OCR)
# A check is written as
#   bright:<n>     mean brightness is at least n (a firmware setup screen is far brighter than
#                  a boot screen or a console)
#   dark:<n>       mean brightness is at most n
#   text:<regex>   the text on the screen matches (extended regex, case ignored)
screen_check() {
  local spec=$1 v
  case "$spec" in
    bright:*|dark:*)
      declare -F screen_brightness >/dev/null || { log_error "screen check '$spec': this provider cannot measure the screen"; return 2; }
      v=$(screen_brightness) || return 1
      log_debug "screen brightness $v"
      if [ "${spec%%:*}" = bright ]; then [ "$v" -ge "${spec#*:}" ]; else [ "$v" -le "${spec#*:}" ]; fi ;;
    text:*)
      declare -F screen_text >/dev/null || { log_error "screen check '$spec': this provider cannot read the screen"; return 2; }
      screen_text | grep -Eiq -- "${spec#text:}" ;;
    *) log_error "unknown screen check '$spec' (bright:<n>, dark:<n> or text:<regex>)"; return 2 ;;
  esac
}

# wait_for_screen SPEC [timeout-ms] [interval-ms]: poll until the check passes.
# A check the provider cannot do (exit 2) fails at once instead of waiting.
wait_for_screen() {
  local spec=$1 deadline=$(( $(date +%s%3N) + ${2:-20000} )) rc
  while :; do
    screen_check "$spec"; rc=$?
    [ "$rc" = 0 ] && { log_info "screen check '$spec' passed"; return 0; }
    [ "$rc" = 2 ] && return 1
    (( $(date +%s%3N) >= deadline )) && break
    sleep_ms "${3:-${SCREEN_CHECK_INTERVAL_MS:-500}}"
  done
  log_error "screen check '$spec' did not pass within ${2:-20000} ms"
  return 1
}

# ---- Key names (one table for every provider) -----------------------------------------------
# A key sequence is a list of tokens:
#   wait:<ms>            pause
#   <Key>                Delete F11 Up Enter a 7 ..., or a raw USB HID usage ID as 0xNN
#   <Mod>+<Mod>+<Key>    a chord, e.g. Ctrl+Alt+Delete
#   <Key>x<N>            the same press N times, e.g. Downx3
# The Go client (jetkvmctl) has the same table; fakefish-jetkvm's tests compare the two.
# ff_key_code NAME: USB HID usage ID (keyboard page), decimal.
ff_key_code() {
  local k="${1,,}"
  case "$k" in
    enter|return) echo 40 ;; esc|escape) echo 41 ;; backspace) echo 42 ;; tab) echo 43 ;; space) echo 44 ;;
    insert) echo 73 ;; home) echo 74 ;; pageup) echo 75 ;; delete|del) echo 76 ;; end) echo 77 ;; pagedown) echo 78 ;;
    right) echo 79 ;; left) echo 80 ;; down) echo 81 ;; up) echo 82 ;;
    kpenter) echo 88 ;; kpdelete|kpdel) echo 99 ;;
    f[1-9]|f1[0-2]) echo $((57 + ${k#f})) ;;
    [a-z]) echo $(( $(printf '%d' "'$k") - 93 )) ;;
    [1-9]) echo $((29 + k)) ;; 0) echo 39 ;;
    0x[0-9a-f][0-9a-f]) echo $((k)) ;;
    *) return 1 ;;
  esac
}
# ff_key_modifier NAME: bit in the HID modifier byte, decimal.
ff_key_modifier() {
  case "${1,,}" in
    ctrl|control) echo 1 ;; shift) echo 2 ;; alt) echo 4 ;; meta|win|super) echo 8 ;;
    rctrl) echo 16 ;; rshift) echo 32 ;; ralt|altgr) echo 64 ;; rmeta) echo 128 ;;
    *) return 1 ;;
  esac
}
# ff_key_steps TOKEN...: one line per step on stdout, "wait <ms>" or "key <modifier-byte> <code>",
# repeats expanded. Fails, printing nothing useful, on the first token it does not know.
ff_key_steps() {
  local tok n i part mod code bit out=""
  for tok in "$@"; do
    [ -n "$tok" ] || continue
    case "${tok,,}" in
      wait:*) [[ "${tok#*:}" =~ ^[0-9]+$ ]] || { log_error "bad wait '$tok'"; return 1; }
              out+="wait ${tok#*:}"$'\n'; continue ;;
    esac
    n=1
    if [[ "$tok" =~ ^(.+)[xX]([0-9]+)$ ]] && ! ff_key_code "$tok" >/dev/null; then
      tok="${BASH_REMATCH[1]}"; n="${BASH_REMATCH[2]}"
    fi
    mod=0
    while [[ "$tok" == *+* ]]; do
      part="${tok%%+*}"; tok="${tok#*+}"
      bit=$(ff_key_modifier "$part") || { log_error "unknown modifier '$part'"; return 1; }
      mod=$((mod | bit))
    done
    code=$(ff_key_code "$tok") || { log_error "unknown key '$tok'"; return 1; }
    for ((i = 0; i < n; i++)); do out+="key $mod $code"$'\n'; done
  done
  printf '%s' "$out"
}
