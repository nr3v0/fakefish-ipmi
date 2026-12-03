#!/bin/bash
# Shared helper for the FakeFish IPMI backend (ASRock Rack / AMI BMCs without Redfish).
# FakeFish exports BMC_ENDPOINT, BMC_USERNAME, BMC_PASSWORD (from the caller's Basic Auth),
# so the real BMC is what validates credentials. The password goes via IPMI_PASSWORD (-E)
# to keep it out of the process list.
set -o pipefail
: "${BMC_ENDPOINT:?BMC_ENDPOINT not set}" "${BMC_USERNAME:?BMC_USERNAME not set}"
export IPMI_PASSWORD="${BMC_PASSWORD}"
IPMI_TIMEOUT="${IPMI_TIMEOUT:-10}"
ipmi() {
  timeout "${IPMI_TIMEOUT}" ipmitool -I lanplus -H "${BMC_ENDPOINT}" -U "${BMC_USERNAME}" -E -R 3 -N 3 "$@"
}
power_status() {
  local out
  out=$(ipmi chassis power status) || return 1
  case "$out" in
    *"is on"*)  echo On ;;
    *"is off"*) echo Off ;;
    *) echo "unexpected: $out" >&2; return 1 ;;
  esac
}
# Wait until power state equals $1, up to $2 seconds.
wait_for() {
  local want=$1 deadline=$((SECONDS + ${2:-30}))
  while (( SECONDS < deadline )); do
    [ "$(power_status)" = "$want" ] && return 0
    sleep 2
  done
  return 1
}
