#!/usr/bin/env bash
# Exercises the IPMI power scripts with tests/fake-ipmitool. No BMC and no container needed.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d); trap 'rm -r "$work"' EXIT
export FAKEFISH_STATE_DIR="$work/state" IPMITOOL="$here/tests/fake-ipmitool" FAKE_DIR="$work" BMC_ENDPOINT=192.0.2.1 BMC_USERNAME=admin BMC_PASSWORD=good
echo off > "$work/power"; : > "$work/calls.log"
s="$here/ipmi_scripts"; fails=0
check() { # description, expected exit code, command...
  local what=$1 want=$2; shift 2
  "$@" >"$work/out" 2>"$work/err"; local rc=$?
  if [ "$rc" = "$want" ]; then echo "ok    $what"; else echo "FAIL  $what (exit $rc, wanted $want)"; sed 's/^/        /' "$work/err"; fails=$((fails + 1)); fi
}
expect() { eval "$1" || { echo "FAIL  expected: $1"; fails=$((fails + 1)); }; }

check "status prints the chassis state"         0 "$s/status.sh";   expect '[ "$(cat $work/out)" = Off ]'
check "power on"                                0 "$s/poweron.sh";  expect '[ "$(cat $work/power)" = on ]'
check "restart while on is a reset"             0 "$s/restart.sh";  expect 'grep -q "chassis power reset" $work/calls.log'
check "power off resets first, then cuts power" 0 "$s/poweroff.sh"; expect '[ "$(cat $work/power)" = off ]'
check "a rejected password exits 3: status"     3 env BMC_PASSWORD=wrong "$s/status.sh"
check "a rejected password exits 3: restart"    3 env BMC_PASSWORD=wrong "$s/restart.sh"
check "an unreachable BMC exits 1, not 3"       1 env FAKE_DOWN=1 "$s/status.sh"
expect '! grep -q "good\|wrong" $work/calls.log'
echo; [ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
