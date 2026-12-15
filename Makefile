# Build, test, and publish the image.
# Run `make help` to list targets. Override any variable on the command line,
# e.g. `make build ENGINE=docker` or `make publish OWNER=my-org VERSION=1.0.0`.

SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

# Container engine: podman if it is installed, otherwise docker.
ENGINE ?= $(shell command -v podman >/dev/null 2>&1 && echo podman || echo docker)

# Image coordinates. OWNER and NAME come from the GitHub origin remote when
# there is one. Without an OWNER, builds get a local-only name.
REGISTRY   ?= ghcr.io
GIT_REMOTE := $(shell git config --get remote.origin.url 2>/dev/null)
GH_SLUG    := $(shell echo '$(GIT_REMOTE)' | sed -nE 's|^.*github\.com[:/]([^/]+/[^/]+)$$|\1|p' | sed 's/\.git$$//' | tr '[:upper:]' '[:lower:]')
OWNER      ?= $(word 1,$(subst /, ,$(GH_SLUG)))
NAME       ?= $(or $(word 2,$(subst /, ,$(GH_SLUG))),$(notdir $(CURDIR)))
IMAGE      ?= $(if $(OWNER),$(REGISTRY)/$(OWNER)/$(NAME),localhost/$(NAME))

# Version tag: the git tag without its leading "v" (v1.2.3 -> 1.2.3), else
# the short commit SHA, else "dev".
VERSION  ?= $(shell git describe --tags --always --dirty 2>/dev/null | sed 's/^v//' || true)
VERSION  := $(or $(VERSION),dev)
REVISION ?= $(shell git rev-parse HEAD 2>/dev/null)
CREATED  := $(shell date -u +%Y-%m-%dT%H:%M:%SZ)

PLATFORMS      ?= linux/amd64,linux/arm64
HADOLINT_IMAGE ?= ghcr.io/hadolint/hadolint:v2.16.1

# Extra flags for `build`/`publish`. Don't add podman's --jobs here. Parallel
# stages make the first build faster (~110s vs ~190s), but with podman 5.7
# they lose layer-cache entries, so later rebuilds redo most steps and use
# several more GB of disk each time.
BUILD_FLAGS ?=

LABELS := \
	--label org.opencontainers.image.version=$(VERSION) \
	--label org.opencontainers.image.created=$(CREATED) \
	$(if $(REVISION),--label org.opencontainers.image.revision=$(REVISION)) \
	$(if $(OWNER),--label org.opencontainers.image.source=https://github.com/$(OWNER)/$(NAME))

.PHONY: help
help: ## Show this help
	@grep -hE '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk -F ':.*?## ' '{printf "  %-10s %s\n", $$1, $$2}'
	@echo
	@echo "  ENGINE=$(ENGINE)  IMAGE=$(IMAGE)  VERSION=$(VERSION)"

.PHONY: lint
lint: ## Lint the Dockerfile with hadolint
	$(ENGINE) run --rm -i $(HADOLINT_IMAGE) < Dockerfile

.PHONY: build
build: ## Build for this machine's platform and load it locally
	$(ENGINE) build $(BUILD_FLAGS) $(LABELS) -t $(IMAGE):$(VERSION) .

.PHONY: test
test: ## Run the smoke tests against the local build
	ENGINE=$(ENGINE) tests/smoke.sh $(IMAGE):$(VERSION)

.PHONY: shell
shell: ## Open a shell in the image (skips the worker entrypoint)
	$(ENGINE) run --rm -it --entrypoint /bin/bash $(IMAGE):$(VERSION)

.PHONY: publish
publish: ## Build for all platforms and push to the registry (CI normally does this)
	@[[ -n "$(OWNER)" ]] || { echo "OWNER is not set (no GitHub origin remote). Use: make publish OWNER=<github-user-or-org>"; exit 1; }
	@[[ "$(VERSION)" != *dirty* && "$(VERSION)" != dev ]] || { echo "Refusing to publish version '$(VERSION)'. Commit your changes, or set VERSION=..."; exit 1; }
ifeq ($(notdir $(ENGINE)),podman)
	-$(ENGINE) rmi $(IMAGE):$(VERSION) >/dev/null 2>&1
	$(ENGINE) build $(BUILD_FLAGS) --platform $(PLATFORMS) --manifest $(IMAGE):$(VERSION) $(LABELS) .
	$(ENGINE) manifest push --all $(IMAGE):$(VERSION) docker://$(IMAGE):$(VERSION)
else
	$(ENGINE) buildx build --platform $(PLATFORMS) $(LABELS) -t $(IMAGE):$(VERSION) --push .
endif

.PHONY: clean
clean: ## Remove the local image
	-$(ENGINE) rmi $(IMAGE):$(VERSION)
