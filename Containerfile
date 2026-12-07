# FakeFish provider for IPMI-only BMCs (ASRock Rack / AMI): the shared core plus the IPMI scripts.
# The core holds the patched FakeFish app (openshift-metal3/fakefish @ 526550a), the script
# library and the UniFi PDU helper. Build it first: `make core`.
ARG CORE_IMAGE=localhost/fakefish-core:latest
FROM ${CORE_IMAGE}

USER 0
RUN dnf -y install ipmitool libnfs-utils gzip && dnf clean all && rm -rf /var/cache/dnf
COPY ipmi_scripts/ /opt/fakefish/custom_scripts/
RUN chmod 755 /opt/fakefish/custom_scripts/*.sh && chown -R 1024 /opt/fakefish/custom_scripts
USER 1024
