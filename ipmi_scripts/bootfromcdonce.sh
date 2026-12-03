#!/bin/bash
# One-time boot override to the (BMC virtual) CD-ROM.
# BOOT_MODE comes from Redfish BootSourceOverrideMode (FakeFish passes it):
#   UEFI   -> chassis bootdev cdrom options=efiboot
#   Legacy -> chassis bootdev cdrom              (BIOS/CSM boot)
. "$(dirname "$0")/common.sh"
case "${BOOT_MODE:-UEFI}" in
  UEFI)   ipmi chassis bootdev cdrom options=efiboot >/dev/null ;;
  Legacy) ipmi chassis bootdev cdrom >/dev/null ;;
  *) echo "bootfromcdonce: unsupported BOOT_MODE '$BOOT_MODE' (UEFI or Legacy)" >&2; exit 1 ;;
esac
