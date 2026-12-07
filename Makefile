# Machines come from .env (git-ignored; copy .env.example). The defaults are documentation addresses.
# INSTANCES holds one <name>=<BMC address>=<port> per machine; nothing here names a machine.
-include .env
INSTANCES                  ?= node1=192.0.2.201=9201 node2=192.0.2.202=9202
VMEDIA_NFS_SERVER          ?= 192.0.2.14
VMEDIA_NFS_EXPORT          ?= /bootstuff
VMEDIA_NFS_SUBDIR          ?= ocp/tnf
FAKEFISH_DEFAULT_BOOT_MODE ?= UEFI

IMAGE ?= localhost/fakefish-ipmi
TAG   ?= latest

CORE_IMAGE ?= localhost/fakefish-core
# Extra flags for podman build of the provider image (see the note in the other providers).
BUILD_FLAGS ?=

# .env is also sourced by bin/bmc-vmedia.sh, where the list has to be quoted: drop the quotes here.
INSTANCES := $(subst ",,$(INSTANCES))
NAMES := $(foreach i,$(INSTANCES),$(word 1,$(subst =, ,$(i))))
UNITS := $(addprefix fakefish-,$(addsuffix .service,$(NAMES)))
OUT   := out
SHELL := /bin/bash
export IMAGE TAG VMEDIA_NFS_SERVER VMEDIA_NFS_EXPORT VMEDIA_NFS_SUBDIR FAKEFISH_DEFAULT_BOOT_MODE

.PHONY: help build core unifi-pdu patch test test-go test-scripts test-app render diff run stop install uninstall status push push-core run-micro1 run-micro2

help: ## List the targets
	@grep -hE '^[a-z0-9-]+:.*## ' $(MAKEFILE_LIST) | sed -E 's/:.*## /\t/' | sort | awk -F'\t' '{printf "  %-14s %s\n", $$1, $$2}'

build: ## Build the IPMI provider image FROM the core (run `make core` first)
	podman build --network host $(BUILD_FLAGS) -f Containerfile --build-arg CORE_IMAGE=$(CORE_IMAGE):$(TAG) -t $(IMAGE):$(TAG) .

# Shared base image for the other providers (fakefish-jetkvm, fakefish-pikvm, ...): the app plus lib/.
core: ## Build the shared base image for the other providers
	podman build --network host -f core/Containerfile -t $(CORE_IMAGE):$(TAG) .

test: test-go test-scripts ## Go and script tests (nothing is contacted); test-app needs the core image

test-go: ## Go tests for the UniFi PDU helper (fake controller)
	go vet ./... && go test ./...

test-scripts: ## IPMI script tests with a stand-in for ipmitool
	tests/run.sh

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

# Quadlet units, one per machine in INSTANCES, written to $(OUT)/ (git-ignored).
render: ## Render the Quadlet units for INSTANCES into out/
	@mkdir -p $(OUT) && rm -f $(OUT)/fakefish-*.container
	@for i in $(INSTANCES); do IFS='=' read -r NAME BMC PORT <<< "$$i"; \
	  test -n "$$NAME" -a -n "$$BMC" -a -n "$$PORT" || { echo "bad INSTANCES entry '$$i' (want name=address=port)"; exit 1; }; \
	  NAME=$$NAME BMC=$$BMC PORT=$$PORT envsubst < quadlet/fakefish-ipmi.container.tpl > $(OUT)/fakefish-$$NAME.container; \
	  echo "rendered $(OUT)/fakefish-$$NAME.container"; done

QUADLET_DIR ?= $(HOME)/.config/containers/systemd
diff: render ## Compare the rendered units with the installed ones
	@rc=0; for f in $(OUT)/fakefish-*.container; do diff -u $(QUADLET_DIR)/$$(basename $$f) $$f || rc=1; done; exit $$rc

run: ## Run every instance as a throw-away container (not persistent)
	@for i in $(INSTANCES); do IFS='=' read -r NAME BMC PORT <<< "$$i"; \
	  podman run -d --rm --name fakefish-$$NAME --network host -e VMEDIA_NFS_SERVER -e VMEDIA_NFS_EXPORT -e VMEDIA_NFS_SUBDIR \
	    $(IMAGE):$(TAG) --remote-bmc $$BMC --listen-port $$PORT; done

stop: ## Remove the containers started by `make run`
	-podman rm -f $(addprefix fakefish-,$(NAMES))

# Persistent: Quadlet user units (with linger enabled they start at boot). An installed unit that
# differs from the rendered one is left alone unless FORCE=1: it may belong to another deployment,
# and replacing it restarts a service that may be somebody's fencing path.
install: render ## Install the rendered units and restart them (FORCE=1 to replace differing units)
	@test -f .env || { echo 'create .env from .env.example first: the units need the real addresses'; exit 1; }
	@for f in $(OUT)/fakefish-*.container; do t=$(QUADLET_DIR)/$$(basename $$f); \
	  if [ -f $$t ] && ! cmp -s $$f $$t && [ "$(FORCE)" != 1 ]; then \
	    echo "$$t exists and differs from $$f. Run 'make diff', then 'make install FORCE=1' to replace it."; exit 1; fi; done
	install -d $(QUADLET_DIR)
	install -m 644 $(OUT)/fakefish-*.container $(QUADLET_DIR)/
	systemctl --user daemon-reload
	systemctl --user restart $(UNITS)

uninstall: ## Stop and remove the installed units
	-systemctl --user stop $(UNITS)
	rm -f $(addprefix $(QUADLET_DIR)/fakefish-,$(addsuffix .container,$(NAMES)))
	systemctl --user daemon-reload

status: ## Show the installed units
	systemctl --user --no-pager status $(UNITS)

run-micro1 run-micro2:
	@echo "$@ is retired: set INSTANCES in .env and use 'make run'"; exit 1

## Push to a registry:  make push REGISTRY=registry.example.com/org   (podman login first)
push: ## Push the provider image: make push REGISTRY=<registry>/<org>
	@test -n "$(REGISTRY)" || { echo "set REGISTRY=<registry>/<org>"; exit 1; }
	podman tag $(IMAGE):$(TAG) $(REGISTRY)/fakefish-ipmi:$(TAG)
	podman push $(REGISTRY)/fakefish-ipmi:$(TAG)

push-core: ## Push the core image: make push-core REGISTRY=<registry>/<org>
	@test -n "$(REGISTRY)" || { echo "set REGISTRY=<registry>/<org>"; exit 1; }
	podman tag $(CORE_IMAGE):$(TAG) $(REGISTRY)/fakefish-core:$(TAG)
	podman push $(REGISTRY)/fakefish-core:$(TAG)
