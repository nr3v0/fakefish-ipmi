#!/bin/bash
# GracefulShutdown only: ACPI soft-off request; returns once the request is accepted (the OS may
# take a while). Fencing never uses this: fence_redfish sends ForceOff/On (poweroff.sh, poweron.sh).
. "$(dirname "$0")/common.sh"
[ "$(power_status)" = Off ] && exit 0
ipmi chassis power soft >/dev/null
