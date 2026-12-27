SHELL := bash
.SHELLFLAGS := -Eeuo pipefail -c
.DEFAULT_GOAL := help
MAKEFLAGS += --no-print-directory

# Passed to the scripts only when set, so that a script can tell an explicit
# choice from a default. Example: make up INSTANCE=dev PROFILE=full
export INSTANCE PROFILE HTTP_PORT POD_CIDR SERVICE_CIDR CONFIRM OFFLINE_ID GITOPS_REVISION GITOPS_REPOSITORY RECOVERY

.PHONY: help
help: ## Show this help
	@awk 'BEGIN{FS=":.*## "} /^[a-z-]+:.*## /{printf "  %-20s %s\n",$$1,$$2}' $(MAKEFILE_LIST)
	@printf '\nVariables: INSTANCE=dev PROFILE=lite|full HTTP_PORT=18080 POD_CIDR= SERVICE_CIDR= CONFIRM=\n'

.PHONY: doctor
doctor: ## Check host, ports, address ranges and ownership (read-only)
	@bootstrap/preflight.sh

.PHONY: up
up: ## Create the cluster foundation or reconcile an existing instance
	@bootstrap/up.sh

.PHONY: deploy
deploy: ## Build and deploy the gateway and the reference workload
	@bootstrap/deploy.sh

.PHONY: gitops
gitops: ## Let Argo CD manage the instance (GITOPS_REVISION=main RECOVERY=<directory>)
	@bootstrap/gitops.sh

.PHONY: rekey
rekey: ## Replace the key that opens the sealed secrets
	@scripts/rekey.sh

.PHONY: verify
verify: ## Test the running instance and write evidence
	@tests/verify.sh

.PHONY: resilience
resilience: ## Interrupt database, API and worker of the instance and test recovery
	@tests/verify.sh disruptive

.PHONY: repeat
repeat: ## Repeat the setup of a disposable instance and prove that nothing changed
	@tests/verify.sh repeat

.PHONY: test
test: ## Run static, safety and application tests (no cluster needed)
	@tests/run.sh static workflows charts controls safety deploy-order gitops supply app

.PHONY: test-image
test-image: ## Build and scan the image, and prove that a vulnerable one is refused
	@tests/run.sh image

.PHONY: status
status: ## Show the instance and how to reach it
	@scripts/status.sh

.PHONY: diff
diff: ## Show drift between live objects and the desired state
	@scripts/diff.sh

.PHONY: down
down: ## Remove one verified instance (CONFIRM=<instance> if it holds data)
	@bootstrap/down.sh

.PHONY: recover-credentials
recover-credentials: ## Restore lost database credentials from the cluster
	@scripts/recover-credentials.sh
