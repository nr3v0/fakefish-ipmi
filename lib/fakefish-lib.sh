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
pdu() { "$UNIFI_PDU_BIN" "$@"; local rc=$?; [ "$rc" -eq "$FF_AUTH_EXIT" ] && rc=1; return "$rc"; }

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
  run_boot_macro || { log_error "boot macro failed; the machine will boot its normal device"; return 1; }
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
