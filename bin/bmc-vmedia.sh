#!/usr/bin/env bash
# Mount an ISO as a virtual CD on the micro1/micro2 AMI BMCs ("Remote Media": the BMC reads it from NFS).
# Uses the same library as FakeFish's mountcd.sh: ipmi_scripts/vmedia.sh. See README.md.
#
#   bmc-vmedia.sh status  <micro1|micro2>                       read-only
#   bmc-vmedia.sh upload  <file.iso> [name.iso]                 copy to the NFS share the BMC reads (no sudo; uses the FakeFish image's nfs-cp)
#   bmc-vmedia.sh mount   <micro1|micro2> <name.iso> [--boot|--boot-legacy]   BMC CONFIG CHANGE
#   bmc-vmedia.sh start   <micro1|micro2>                       restart redirection of the registered image
#   bmc-vmedia.sh unmount <micro1|micro2>                       BMC CONFIG CHANGE
#
# --boot sets a one-time UEFI boot from CD (bootdev cdrom options=efiboot); --boot-legacy a one-time BIOS/CSM
# boot from CD (bootdev cdrom). Never changes power state.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
set -a; . "$root/.env"; set +a
IMAGE=${FAKEFISH_IMAGE:-localhost/fakefish-ipmi:latest}

usage() { sed -n '2,12p' "$0"; exit 1; }
die() { echo "error: $*" >&2; exit 1; }

bmc_for() {
  case ${1:-} in
    micro1) echo "$MICRO1_BMC" ;;
    micro2) echo "$MICRO2_BMC" ;;
    *) die "host must be micro1 or micro2" ;;
  esac
}

use_bmc() {
  export BMC_ENDPOINT BMC_USERNAME=$BMC_USER BMC_PASSWORD=$BMC_PASS
  BMC_ENDPOINT=$(bmc_for "$1")
  . "$root/ipmi_scripts/vmedia.sh"
  trap vm_logout EXIT
  vm_login
}

cmd=${1:-}; shift || true
case $cmd in
  status)
    use_bmc "${1:-}"; vm_status ;;
  upload)
    iso=${1:-}; name=${2:-$(basename "${iso:-x}")}
    [[ -f $iso ]] || die "usage: upload <file.iso> [name.iso]"
    [[ $name == *.iso && $name != */* && ${#name} -le 32 ]] || die "name must be a .iso file name, 32 characters max (BMC limit): $name"
    export VMEDIA_NFS_SERVER=${VMEDIA_NFS_SERVER:?set VMEDIA_NFS_SERVER in .env} VMEDIA_NFS_EXPORT=${VMEDIA_NFS_EXPORT:-/bootstuff} VMEDIA_NFS_SUBDIR=${VMEDIA_NFS_SUBDIR:-ocp/tnf}
    dest="nfs://$VMEDIA_NFS_SERVER$VMEDIA_NFS_EXPORT/$VMEDIA_NFS_SUBDIR/$name?version=3"
    podman run --rm --network host --entrypoint nfs-cp --security-opt label=disable -v "$(realpath "$iso"):/in.iso:ro" "$IMAGE" /in.iso "$dest"
    echo "uploaded to $VMEDIA_NFS_SERVER:$VMEDIA_NFS_EXPORT/$VMEDIA_NFS_SUBDIR/$name" ;;
  mount)
    host=${1:-}; name=${2:-}; boot=${3:-}
    [[ -n $name ]] || usage
    use_bmc "$host"
    vm_attach "$name"
    vm_status
    case $boot in
      --boot) IPMI_PASSWORD=$BMC_PASS ipmitool -I lanplus -H "$BMC_ENDPOINT" -U "$BMC_USER" -E chassis bootdev cdrom options=efiboot ;;
      --boot-legacy) IPMI_PASSWORD=$BMC_PASS ipmitool -I lanplus -H "$BMC_ENDPOINT" -U "$BMC_USER" -E chassis bootdev cdrom ;;
      "") ;;
      *) die "unknown option $boot (use --boot or --boot-legacy)" ;;
    esac ;;
  start)
    use_bmc "${1:-}"; vm_start; vm_status ;;
  unmount)
    use_bmc "${1:-}"; vm_stop; vm_status ;;
  *) usage ;;
esac
