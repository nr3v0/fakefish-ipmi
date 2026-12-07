#!/usr/bin/env bash
# Mount an ISO as a virtual CD on an ASRock Rack / AMI BMC ("Remote Media": the BMC reads it from NFS).
# Uses the same library as FakeFish's mountcd.sh: ipmi_scripts/vmedia.sh. See README.md.
#
#   bmc-vmedia.sh status  <name>                       read-only
#   bmc-vmedia.sh upload  <file.iso> [name.iso]                 copy to the NFS share the BMC reads (no sudo; uses the FakeFish image's nfs-cp)
#   bmc-vmedia.sh mount   <name> <name.iso> [--boot|--boot-legacy]   BMC CONFIG CHANGE
#   bmc-vmedia.sh start   <name>                       restart redirection of the registered image
#   bmc-vmedia.sh unmount <name>                       BMC CONFIG CHANGE
#
# --boot sets a one-time UEFI boot from CD (bootdev cdrom options=efiboot); --boot-legacy a one-time BIOS/CSM
# boot from CD (bootdev cdrom). Never changes power state.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
set -a; . "$root/.env"; set +a   # INSTANCES must be quoted there: INSTANCES="a=... b=..."
IMAGE=${FAKEFISH_IMAGE:-localhost/fakefish-ipmi:latest}

usage() { sed -n '2,12p' "$0"; exit 1; }
die() { echo "error: $*" >&2; exit 1; }

# The BMC address of a machine named in INSTANCES (.env): <name>=<BMC address>=<port> ...
bmc_for() {
  local i
  for i in ${INSTANCES:-}; do
    [ "${i%%=*}" = "${1:-}" ] && { i=${i#*=}; echo "${i%%=*}"; return 0; }
  done
  die "host must be one of the names in INSTANCES (.env)"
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
