# Machine addresses come from .env (git-ignored; copy .env.example). The defaults are documentation addresses.
-include .env
MICRO1_BMC        ?= 192.0.2.201
MICRO2_BMC        ?= 192.0.2.202
VMEDIA_NFS_SERVER ?= 192.0.2.14

IMAGE ?= localhost/fakefish-ipmi
TAG   ?= latest

CORE_IMAGE ?= localhost/fakefish-core

.PHONY: build core unifi-pdu patch run-micro1 run-micro2 stop test install uninstall status

build:
	podman build --network host -f Containerfile -t $(IMAGE):$(TAG) .

# Shared base image for the other providers (fakefish-jetkvm, fakefish-pikvm, ...): the app plus lib/.
core:
	podman build --network host -f core/Containerfile -t $(CORE_IMAGE):$(TAG) .

# Go tests for the UniFi PDU helper (fake controller; nothing is contacted).
test:
	go vet ./... && go test ./...

# Build the helper into bin/ (git-ignored) so the scripts can be run from a checkout.
unifi-pdu:
	CGO_ENABLED=0 go build -trimpath -o bin/unifi-pdu ./cmd/unifi-pdu

# Regenerate the record of what we changed vs upstream.
patch:
	-diff -ruN upstream/app app > patches/fakefish-tnf.patch

run-micro1:
	podman run -d --rm --name fakefish-micro1 --network host $(IMAGE):$(TAG) --remote-bmc $(MICRO1_BMC) --listen-port 9201
run-micro2:
	podman run -d --rm --name fakefish-micro2 --network host $(IMAGE):$(TAG) --remote-bmc $(MICRO2_BMC) --listen-port 9202

stop:
	-podman rm -f fakefish-micro1 fakefish-micro2

# Persistent: Quadlet user units (linger is enabled, so they start at boot).
QUADLET_DIR ?= $(HOME)/.config/containers/systemd
install:
	install -d $(QUADLET_DIR)
	@test -f .env || { echo 'create .env from .env.example first: the units need the real addresses'; exit 1; }
	sed -e 's/@BMC@/$(MICRO1_BMC)/g' -e 's/@VMEDIA_NFS_SERVER@/$(VMEDIA_NFS_SERVER)/g' quadlet/fakefish-micro1.container > $(QUADLET_DIR)/fakefish-micro1.container
	sed -e 's/@BMC@/$(MICRO2_BMC)/g' -e 's/@VMEDIA_NFS_SERVER@/$(VMEDIA_NFS_SERVER)/g' quadlet/fakefish-micro2.container > $(QUADLET_DIR)/fakefish-micro2.container
	systemctl --user daemon-reload
	systemctl --user restart fakefish-micro1.service fakefish-micro2.service

uninstall:
	-systemctl --user stop fakefish-micro1.service fakefish-micro2.service
	rm -f $(QUADLET_DIR)/fakefish-micro1.container $(QUADLET_DIR)/fakefish-micro2.container
	systemctl --user daemon-reload

status:
	systemctl --user --no-pager status fakefish-micro1.service fakefish-micro2.service

## Push to a registry:  make push REGISTRY=registry.example.com/org   (podman login first)
push:
	@test -n "$(REGISTRY)" || { echo "set REGISTRY=<registry>/<org>"; exit 1; }
	podman tag $(IMAGE):$(TAG) $(REGISTRY)/fakefish-ipmi:$(TAG)
	podman push $(REGISTRY)/fakefish-ipmi:$(TAG)

push-core:
	@test -n "$(REGISTRY)" || { echo "set REGISTRY=<registry>/<org>"; exit 1; }
	podman tag $(CORE_IMAGE):$(TAG) $(REGISTRY)/fakefish-core:$(TAG)
	podman push $(REGISTRY)/fakefish-core:$(TAG)
