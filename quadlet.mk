# Running FakeFish, the same in every FakeFish provider repository (keep this file identical
# across them). The including Makefile sets PROVIDER and IMAGE / TAG.
#
# Persistent: one rootless Quadlet user unit per machine, rendered from
# quadlet/fakefish-$(PROVIDER).container.tpl with envsubst (render, diff, install, uninstall, status).
# Throw-away: the same image as plain containers, to try something (run, stop).
# Machines come from INSTANCES in .env: "<name>=<device address>=<port> ...".
# Per-machine settings live in ~/.config/fakefish/fakefish-<name>.env (created on install);
# both ways of running read that file. Only INSTANCES is taken from .env.
INSTANCES       ?= $(shell test -f .env && sed -n 's/^INSTANCES=//p' .env)
QUADLET_TPL     ?= quadlet/fakefish-$(PROVIDER).container.tpl
QUADLET_DIR     ?= $(HOME)/.config/containers/systemd
QUADLET_ENV_DIR ?= $(HOME)/.config/fakefish
QUADLET_OUT     ?= out
# A local image is never pulled; a registry image is pulled when missing.
PULL            ?= $(if $(filter localhost/%,$(IMAGE)),never,missing)
# Extra podman options for `make run`, e.g. a secret:
#   RUN_FLAGS="--secret fakefish_ssh_key,type=mount,uid=1024,gid=1024,mode=400"
RUN_FLAGS       ?=
QUADLET_INSTANCES := $(subst ",,$(INSTANCES))
QUADLET_NAMES     := $(foreach i,$(QUADLET_INSTANCES),$(firstword $(subst =, ,$(subst :, ,$(i)))))
QUADLET_UNITS     := $(addprefix fakefish-,$(addsuffix .service,$(QUADLET_NAMES)))
QUADLET_FILES     := $(addprefix $(QUADLET_OUT)/fakefish-,$(addsuffix .container,$(QUADLET_NAMES)))
SHELL := /bin/bash
export IMAGE TAG PULL

.PHONY: render diff install uninstall status run stop

render: ## Render one Quadlet unit per entry in INSTANCES into out/
	@test -n "$(QUADLET_INSTANCES)" || { echo 'set INSTANCES in .env: "<name>=<device address>=<port> ..."'; exit 1; }
	@mkdir -p $(QUADLET_OUT)
	@for i in $(QUADLET_INSTANCES); do \
	  case "$$i" in *=*) IFS='=' read -r NAME DEVICE PORT <<< "$$i" ;; *) IFS=':' read -r NAME DEVICE PORT <<< "$$i" ;; esac; \
	  test -n "$$NAME" -a -n "$$DEVICE" -a -n "$$PORT" || { echo "bad INSTANCES entry '$$i' (want name=address=port)"; exit 1; }; \
	  NAME=$$NAME DEVICE=$$DEVICE PORT=$$PORT envsubst '$$NAME $$DEVICE $$PORT $$IMAGE $$TAG $$PULL' < $(QUADLET_TPL) > $(QUADLET_OUT)/fakefish-$$NAME.container; \
	  echo "rendered $(QUADLET_OUT)/fakefish-$$NAME.container"; done

diff: render ## Compare the rendered units with the installed ones
	@rc=0; for f in $(QUADLET_FILES); do diff -u $(QUADLET_DIR)/$$(basename $$f) $$f || rc=1; done; exit $$rc

# An installed unit that differs from the rendered one is left alone unless FORCE=1: it may
# belong to another deployment, and replacing it restarts a service somebody relies on.
install: render ## Install the rendered units and restart them (FORCE=1 to replace differing units)
	@test -f .env || { echo 'create .env from .env.example first: the units need the real addresses'; exit 1; }
	@for f in $(QUADLET_FILES); do t=$(QUADLET_DIR)/$$(basename $$f); \
	  if [ -f $$t ] && ! cmp -s $$f $$t && [ "$(FORCE)" != 1 ]; then \
	    echo "$$t exists and differs from $$f. Run 'make diff', then 'make install FORCE=1' to replace it."; exit 1; fi; done
	@for s in $$(sed -n 's/^Secret=\([^,]*\).*/\1/p' $(QUADLET_FILES) | sort -u); do \
	  podman secret exists $$s || { echo "podman secret '$$s' is missing: create it, or remove its Secret= line from $(QUADLET_TPL)"; exit 1; }; done
	install -d $(QUADLET_DIR) $(QUADLET_ENV_DIR)
	@for n in $(QUADLET_NAMES); do e=$(QUADLET_ENV_DIR)/fakefish-$$n.env; \
	  test -f $$e || { install -m 600 quadlet/instance.env.example $$e; echo "created $$e"; }; done
	install -m 644 $(QUADLET_FILES) $(QUADLET_DIR)/
	systemctl --user daemon-reload
	systemctl --user restart $(QUADLET_UNITS)

uninstall: ## Stop and remove the installed units (the per-machine env files are kept)
	-systemctl --user stop $(QUADLET_UNITS)
	-cd $(QUADLET_DIR) && unlink-units() { for n in "$$@"; do test ! -e fakefish-$$n.container || unlink fakefish-$$n.container; done; }; unlink-units $(QUADLET_NAMES)
	systemctl --user daemon-reload

status: ## Show the installed units
	systemctl --user --no-pager status $(QUADLET_UNITS)

# The containers are named fakefish-run-<name>, so they can never be mistaken for, or stopped
# in place of, an installed unit's container (fakefish-<name>). A port that an installed unit
# already holds makes the start fail, which is the wanted answer.
run: ## Start every instance as a throw-away container named fakefish-run-<name> (RUN_FLAGS for extra podman options)
	@test -n "$(QUADLET_INSTANCES)" || { echo 'set INSTANCES in .env: "<name>=<device address>=<port> ..."'; exit 1; }
	@for i in $(QUADLET_INSTANCES); do \
	  case "$$i" in *=*) IFS='=' read -r NAME DEVICE PORT <<< "$$i" ;; *) IFS=':' read -r NAME DEVICE PORT <<< "$$i" ;; esac; \
	  e=$(QUADLET_ENV_DIR)/fakefish-$$NAME.env; envfile=; test ! -f $$e || envfile="--env-file $$e"; \
	  podman run -d --rm --pull=$(PULL) --name fakefish-run-$$NAME -p $$PORT:9000 $$envfile $(RUN_FLAGS) $(IMAGE):$(TAG) --remote-bmc $$DEVICE >/dev/null \
	    && echo "fakefish-run-$$NAME: https://localhost:$$PORT/redfish/v1/ -> $$DEVICE" || exit 1; done

stop: ## Remove the containers started by `make run`
	-podman rm -f $(addprefix fakefish-run-,$(QUADLET_NAMES))
