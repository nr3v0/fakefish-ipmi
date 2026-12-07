#!/bin/bash
# Hard restart (ForceRestart/GracefulRestart/PowerCycle), whether the node is on or off.
# On: `chassis power reset` pulses the reset line, an immediate warm reset with no ACPI event.
# Not `power off` + `power on`: this BMC's power off is a button press the OS sees first (poweroff.sh).
# Off: power on.
. "$(dirname "$0")/common.sh"
if [ "$(power_status)" = On ]; then
  ipmi chassis power reset >/dev/null || exit $?
  # The chassis stays On through a reset; confirm the BMC still answers and reports On.
  sleep 2
  wait_for_state On 30
else
  ipmi chassis power on >/dev/null || exit $?
  wait_for_state On 30
fi
