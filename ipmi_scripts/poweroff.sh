#!/bin/bash
# Hard power off (fencing). Succeeds only once the BMC reports the chassis Off.
# This ASRock/AMI BMC implements `chassis power off` as a held power-button press: the OS sees
# "Power key pressed short" and starts a graceful shutdown in the ~4 s before power is cut
# (seen on both nodes during the 2026-11-22 fence race). So pulse the reset line first: that
# stops the OS at once with no ACPI event, and the power-off then lands during POST.
. "$(dirname "$0")/common.sh"
[ "$(power_status)" = Off ] && exit 0
ipmi chassis power reset >/dev/null || echo "poweroff: reset before off failed, powering off anyway" >&2
ipmi chassis power off >/dev/null || exit $?
wait_for_state Off 30
