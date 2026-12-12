#!/bin/bash
# Shared helper for the FakeFish IPMI backend (ASRock Rack / AMI BMCs without Redfish).
# FakeFish exports BMC_ENDPOINT, BMC_USERNAME, BMC_PASSWORD (from the caller's Basic Auth),
# so the real BMC is what validates credentials. The password goes via IPMI_PASSWORD (-E)
# to keep it out of the process list.
set -o pipefail
: "${BMC_ENDPOINT:?BMC_ENDPOINT not set}" "${BMC_USERNAME:?BMC_USERNAME not set}"
# The shared library (logging, wait_for_state, the exit-code contract) comes with the core image;
# from a checkout it is found next to this folder.
. "${FAKEFISH_LIB:-$(dirname "${BASH_SOURCE[0]}")/../lib/fakefish-lib.sh}"
export IPMI_PASSWORD="${BMC_PASSWORD}"
IPMI_TIMEOUT="${IPMI_TIMEOUT:-10}"
# Exit code 3 means the BMC rejected the user name or password: FakeFish answers 401 for it.
# Some BMCs say why ("RAKP 2 HMAC is invalid", "unauthorized name"). Others just stop answering
# the session setup, and ipmitool then prints only "Unable to establish IPMI v2 / RMCP+ session",
# the same line as for a BMC that is not there. ipmi-probe.py tells the two apart without a login.
ipmi() {
  local err rc
  err=$(mktemp)
  timeout "${IPMI_TIMEOUT}" "${IPMITOOL:-ipmitool}" -I lanplus -H "${BMC_ENDPOINT}" -U "${BMC_USERNAME}" -E -R 3 -N 3 "$@" 2>"$err"
  rc=$?
  cat "$err" >&2
  if [ "$rc" -ne 0 ] && grep -qiE 'RAKP 2 HMAC is invalid|unauthorized name' "$err"; then
    rc=$FF_AUTH_EXIT
  elif [ "$rc" -ne 0 ] && grep -qi 'Unable to establish IPMI v2 / RMCP+ session' "$err" \
      && ${IPMI_PROBE:-"$(dirname "${BASH_SOURCE[0]}")/ipmi-probe.py"} "${BMC_ENDPOINT}"; then
    log_error "the BMC at ${BMC_ENDPOINT} answers IPMI but refused the session: check the user name, the password and that user's IPMI privilege"
    rc=$FF_AUTH_EXIT
  fi
  rm -f "$err"
  return "$rc"
}
power_status() {
  local out
  out=$(ipmi chassis power status) || return $?
  case "$out" in
    *"is on"*)  echo On ;;
    *"is off"*) echo Off ;;
    *) log_error "unexpected answer from the BMC: $out"; return 1 ;;
  esac
}
