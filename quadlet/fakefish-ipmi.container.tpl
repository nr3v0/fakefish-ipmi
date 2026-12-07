# FakeFish (Redfish -> IPMI) for ${NAME}. Rendered by `make render` from .env; installed by `make install`.
[Unit]
Description=FakeFish Redfish-to-IPMI for ${NAME} (BMC ${BMC}, port ${PORT})
After=network-online.target

[Container]
Image=${IMAGE}:${TAG}
Pull=never
ContainerName=fakefish-${NAME}
Network=host
# Virtual media: the BMC reads ISOs that mountcd.sh copies to this NFS export (see ipmi_scripts/vmedia.sh).
Environment=VMEDIA_NFS_SERVER=${VMEDIA_NFS_SERVER}
Environment=VMEDIA_NFS_EXPORT=${VMEDIA_NFS_EXPORT}
Environment=VMEDIA_NFS_SUBDIR=${VMEDIA_NFS_SUBDIR}
# One-time CD boot mode when a Redfish Boot PATCH omits BootSourceOverrideMode (UEFI or Legacy).
Environment=FAKEFISH_DEFAULT_BOOT_MODE=${FAKEFISH_DEFAULT_BOOT_MODE}
Exec=--remote-bmc ${BMC} --listen-port ${PORT}

[Service]
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
