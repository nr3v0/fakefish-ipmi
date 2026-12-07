#!/bin/bash
# Prints the name of the ISO the BMC has attached as its virtual CD, or nothing if none is.
# FakeFish runs this for GET VirtualMedia/Cd, so the answer survives a container restart.
set -uo pipefail
. "$(dirname "$0")/vmedia.sh"
trap vm_logout EXIT
vm_login || exit 1
entry=$(vm_cd_entry) || exit 1
if grep -q "'START_FLAG' : 1" <<<"$entry" && grep -q "'STATUS_FLAG' : 0," <<<"$entry"; then
  name=$(grep -oE "'IMG_NAME' : '[^']*" <<<"$entry" | sed -E "s/.*'//")
  echo "${name:-attached}"
fi
exit 0
