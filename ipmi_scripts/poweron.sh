#!/bin/bash
. "$(dirname "$0")/common.sh"
[ "$(power_status)" = On ] && exit 0
ipmi chassis power on >/dev/null || exit $?
wait_for_state On 30
