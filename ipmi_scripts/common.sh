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
ipmi() {
  local err rc
  err=$(mktemp)
  timeout "${IPMI_TIMEOUT}" "${IPMITOOL:-ipmitool}" -I lanplus -H "${BMC_ENDPOINT}" -U "${BMC_USERNAME}" -E -R 3 -N 3 "$@" 2>"$err"
  rc=$?
  cat "$err" >&2
  if [ "$rc" -ne 0 ] && grep -qiE 'RAKP 2 HMAC is invalid|unauthorized name' "$err"; then rc=$FF_AUTH_EXIT; fi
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
