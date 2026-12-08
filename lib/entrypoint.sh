#!/bin/sh
# Entrypoint of every FakeFish image. Installs the SSH key that some providers use to reach
# their KVM as root, if one was provided (podman secret fakefish_ssh_key, or FAKEFISH_SSH_KEY),
# then starts FakeFish. Arguments that start with "-" go to FakeFish; anything else is run as is.
set -e
key=/opt/fakefish/.ssh/id_fakefish
umask 177
if [ -n "${FAKEFISH_SSH_KEY:-}" ]; then
  printf '%s\n' "$FAKEFISH_SSH_KEY" > "$key"
elif [ -f /run/secrets/fakefish_ssh_key ]; then
  cat /run/secrets/fakefish_ssh_key > "$key"
fi
umask 022
if [ $# -eq 0 ] || [ "${1#-}" != "$1" ]; then
  set -- /usr/bin/python3 -u /opt/fakefish/fakefish.py "$@"
fi
exec "$@"
