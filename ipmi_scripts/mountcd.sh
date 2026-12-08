#!/bin/bash
# Redfish VirtualMedia.InsertMedia: mountcd.sh <image URL>
# The BMC can only read ISOs from NFS ("Remote Media"), so:
#   1. stop any virtual CD that is attached
#   2. download the URL into the container
#   3. copy it to the NFS share as fakefish-<bmc-ip>.iso with libnfs nfs-cp (no mount, no root)
#   4. register that file on the BMC and start the virtual CD (see vmedia.sh)
# The script does not change power state or boot order; Redfish Boot PATCH runs bootfromcdonce.sh separately.
set -euo pipefail
here=$(dirname "$0")
. "$here/vmedia.sh"
trap vm_logout EXIT

url=${1:?usage: mountcd.sh <image URL>}
[[ $url =~ ^https?:// ]] || { echo "mountcd: only http(s) image URLs are supported" >&2; exit 1; }
name="fakefish-${BMC_ENDPOINT//[^0-9A-Za-z]/-}.iso"
nfs_url="nfs://$VMEDIA_NFS_SERVER$VMEDIA_NFS_EXPORT/$VMEDIA_NFS_SUBDIR/$name?version=3"

vm_login
vm_stop

umask 022
iso="$_vm_tmp/image.iso"
echo "mountcd: downloading $url" >&2
ff_tls "$url" || exit 1
ff_curl -fsSL --proto '=http,https' --retry 3 -o "$iso" -- "$url"
[[ -s $iso ]] || { echo "mountcd: downloaded image is empty" >&2; exit 1; }

echo "mountcd: copying $(stat -c %s "$iso") bytes to $VMEDIA_NFS_SERVER:$VMEDIA_NFS_EXPORT/$VMEDIA_NFS_SUBDIR/$name" >&2
nfs-cp "$iso" "$nfs_url" >&2
rm -f "$iso"

vm_attach "$name"
vm_is_attached || { echo "mountcd: BMC did not report the virtual CD as attached" >&2; vm_status >&2; exit 1; }
echo "mountcd: $name attached on $BMC_ENDPOINT" >&2
