# FakeFish (openshift-metal3/fakefish @ 526550a) patched for TNF fencing on IPMI-only BMCs.
FROM registry.fedoraproject.org/fedora:42

RUN dnf -y install python3 python3-flask python3-requests python3-cryptography python3-pyOpenSSL ipmitool libnfs-utils curl gzip && \
    dnf clean all && rm -rf /var/cache/dnf

RUN mkdir -p /opt/fakefish
COPY app/fakefish.py /opt/fakefish/
COPY app/templates /opt/fakefish/templates
COPY ipmi_scripts /opt/fakefish/custom_scripts

WORKDIR /opt/fakefish
RUN chown -R 1024 /opt/fakefish && chmod 755 /opt/fakefish/custom_scripts/*.sh
USER 1024
EXPOSE 9000
STOPSIGNAL SIGINT
ENTRYPOINT ["/usr/bin/python3", "-u", "/opt/fakefish/fakefish.py"]
