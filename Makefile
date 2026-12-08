# Machines come from INSTANCES in .env (git-ignored; copy .env.example), read by quadlet.mk:
# one <name>=<BMC address>=<port> per machine. Nothing else is taken from .env here, and
# nothing here names a machine. Per-machine settings (NFS export for virtual media, boot
# mode) live in the instance env file: quadlet/instance.env.example.
IMAGE ?= localhost/fakefish-ipmi
TAG   ?= latest

CORE_IMAGE ?= localhost/fakefish-core
# Extra flags for podman build of the provider image (see the note in the other providers).
BUILD_FLAGS ?=
# The release number of this repository (semantic versioning; see CHANGELOG.md). It is written
# into the image as a label, and a release pushes the image as v$(VERSION) as well as latest.
VERSION    := $(shell cat VERSION)
VERSION_LABEL := --label org.opencontainers.image.version=$(VERSION)
# PLATFORM=linux/arm64 builds for another architecture (needs qemu-user-static on the build host).
PLATFORM   ?=
PLATFORM_FLAG := $(if $(PLATFORM),--platform $(PLATFORM))


.PHONY: help build core unifi-pdu patch test test-go test-scripts test-app push push-core run-micro1 run-micro2 version

help: ## List the targets
	@grep -hE '^[a-z0-9-]+:.*## ' $(MAKEFILE_LIST) | sed -E 's/:.*## /\t/' | sort | awk -F'\t' '{printf "  %-14s %s\n", $$1, $$2}'

version: ## Print the release number (the VERSION file)
	@echo $(VERSION)

build: ## Build the IPMI provider image FROM the core (run `make core` first)
	podman build --network host $(PLATFORM_FLAG) $(VERSION_LABEL) $(BUILD_FLAGS) -f Containerfile --build-arg CORE_IMAGE=$(CORE_IMAGE):$(TAG) -t $(IMAGE):$(TAG) .

# Shared base image for the other providers (fakefish-jetkvm, fakefish-pikvm, ...): the app plus lib/.
core: ## Build the shared base image for the other providers
	podman build --network host $(PLATFORM_FLAG) $(VERSION_LABEL) -f core/Containerfile -t $(CORE_IMAGE):$(TAG) .

test: test-go test-scripts ## Go and script tests (nothing is contacted); test-app needs the core image

test-go: ## Go tests for the UniFi PDU helper (fake controller)
	go vet ./... && go test ./...

test-scripts: ## IPMI script tests with a stand-in for ipmitool
	tests/run.sh
	tests/tls-test.sh

# The app runs inside the core image (it has Flask) with the working tree's fakefish.py and stub scripts.
test-app: ## Test the Redfish app in the core image (run `make core` first)
	podman run --rm --network none --security-opt label=disable \
	  -v $(CURDIR)/app/fakefish.py:/opt/fakefish/fakefish.py:ro -v $(CURDIR)/tests:/tests:ro \
	  --entrypoint /bin/bash $(CORE_IMAGE):$(TAG) /tests/app-test.sh

# Build the helper into bin/ (git-ignored) so the scripts can be run from a checkout.
unifi-pdu: ## Build bin/unifi-pdu for use from a checkout
	CGO_ENABLED=0 go build -trimpath -o bin/unifi-pdu ./cmd/unifi-pdu

# Regenerate the record of what we changed vs upstream.
patch: ## Regenerate patches/fakefish-tnf.patch (changes against upstream)
	-diff -ruN upstream/app app > patches/fakefish-tnf.patch

# Running it: Quadlet user units (render, diff, install, uninstall, status) or throw-away containers (run, stop).
PROVIDER := ipmi
include quadlet.mk

run-micro1 run-micro2:
	@echo "$@ is retired: set INSTANCES in .env and use 'make run' (quadlet.mk)"; exit 1

## Push to a registry:  make push REGISTRY=registry.example.com/org   (podman login first)
push: ## Push the provider image: make push REGISTRY=<registry>/<org>
	@test -n "$(REGISTRY)" || { echo "set REGISTRY=<registry>/<org>"; exit 1; }
	podman tag $(IMAGE):$(TAG) $(REGISTRY)/fakefish-ipmi:$(TAG)
	podman push $(REGISTRY)/fakefish-ipmi:$(TAG)

push-core: ## Push the core image: make push-core REGISTRY=<registry>/<org>
	@test -n "$(REGISTRY)" || { echo "set REGISTRY=<registry>/<org>"; exit 1; }
	podman tag $(CORE_IMAGE):$(TAG) $(REGISTRY)/fakefish-core:$(TAG)
	podman push $(REGISTRY)/fakefish-core:$(TAG)
