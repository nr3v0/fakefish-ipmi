#!/bin/bash
# Redfish VirtualMedia.EjectMedia: stop the BMC's virtual CD. The ISO stays on the NFS share.
set -euo pipefail
. "$(dirname "$0")/vmedia.sh"
trap vm_logout EXIT
vm_login
vm_stop
