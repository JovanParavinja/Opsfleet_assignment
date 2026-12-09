# Front door for the EKS + Karpenter POC. Run `make` to list the targets.
#
# Override any tool binary, e.g. `make plan TERRAFORM=/opt/terraform-1.17.3/terraform`.
# Scripts that call AWS print their commands instead of running them with
# DRY_RUN=1, e.g. `make down DRY_RUN=1`.

TERRAFORM  ?= terraform
KUBECTL    ?= kubectl
HELM       ?= helm
AWS        ?= aws
TFLINT     ?= tflint
CHECKOV    ?= checkov
GITLEAKS   ?= gitleaks
SHELLCHECK ?= shellcheck
# helm-unittest (Helm 4.3 + plugin v1.3.0) in Docker; with the plugin installed: HELM_UNITTEST="helm unittest"
HELM_UNITTEST ?= docker run --rm -v "$(CURDIR)":/apps helmunittest/helm-unittest:4.3.0-1.3.0

# The scripts read the same tool variables.
export TERRAFORM KUBECTL HELM AWS

CHART_DIR          := charts/karpenter-nodepools
# Example values for linting and scanning the chart; Terraform passes the real ones.
CHART_VALUES       := --set clusterName=eks-karpenter-poc \
                      --set nodeRoleName=eks-karpenter-poc-karpenter-node \
                      --set amiAlias=bottlerocket@v1.71.0
RENDERED_NODEPOOLS := karpenter-nodepools.rendered.yaml
# Absolute path: with --recursive, tflint otherwise looks for a config in each module directory.
TFLINT_CONFIG      := $(CURDIR)/.tflint.hcl
GITLEAKS_FLAGS     := $(strip --no-banner --redact $(if $(wildcard .gitleaks.toml),--config .gitleaks.toml))

.DEFAULT_GOAL := help
# Composite targets (up, ci) list their steps as prerequisites: keep them in order.
.NOTPARALLEL:
.PHONY: help bootstrap init plan apply up kubeconfig down demo demo-clean \
        fmt fmt-check validate lint test validate-k8s render security ci init-offline

##@ Deploy (needs AWS credentials)

bootstrap: ## Create the remote-state bucket and backend.hcl (once per account)
	bash scripts/ensure-spot-slr.sh
	$(TERRAFORM) -chdir=bootstrap init -input=false
	$(TERRAFORM) -chdir=bootstrap apply

init: backend.hcl ## Initialise the root stack with the remote state
	$(TERRAFORM) init -input=false -backend-config=backend.hcl

plan: ## Show what Terraform would change
	$(TERRAFORM) plan

apply: ## Create or update the VPC, EKS cluster and Karpenter
	$(TERRAFORM) apply

up: init apply kubeconfig ## Deploy everything: init, apply, kubeconfig

kubeconfig: ## Point kubectl at the cluster
	$(AWS) eks update-kubeconfig --region "$$($(TERRAFORM) output -raw region)" --name "$$($(TERRAFORM) output -raw cluster_name)"

down: ## Remove Karpenter nodes first, then terraform destroy
	bash scripts/teardown.sh

##@ Demo

demo: ## Run the x86, Graviton and multi-arch examples and show their nodes
	bash scripts/demo.sh

demo-clean: ## Delete the example workloads
	$(KUBECTL) delete -f examples/ --ignore-not-found

##@ Checks (no AWS needed; `make ci` runs them all)

fmt: ## Format all Terraform files
	$(TERRAFORM) fmt -recursive

fmt-check: ## Fail if a Terraform file is not formatted
	$(TERRAFORM) fmt -check -recursive -diff

validate: init-offline ## Validate the root and bootstrap stacks
	$(TERRAFORM) validate
	$(TERRAFORM) -chdir=bootstrap validate

# tflint evaluates the registry modules too (call_module_type = "all"), so they
# must be downloaded first: init-offline.
lint: init-offline ## Lint Terraform (tflint with the AWS ruleset) and shell scripts
	$(TFLINT) --init --config="$(TFLINT_CONFIG)"
	$(TFLINT) --recursive --config="$(TFLINT_CONFIG)"
	$(SHELLCHECK) scripts/*.sh scripts/tests/*.sh

test: init-offline ## Unit tests: terraform test (mocked AWS), helm-unittest, script tests
	$(TERRAFORM) test
	$(TERRAFORM) -chdir=bootstrap test
	$(HELM) lint --strict $(CHART_DIR) $(CHART_VALUES)
	$(HELM_UNITTEST) $(CHART_DIR)
	bash scripts/tests/run.sh

validate-k8s: ## Validate chart and examples against the Karpenter CRDs on kind
	bash scripts/validate-manifests.sh

render: ## Render the node-pool chart with example values
	$(HELM) template karpenter-nodepools $(CHART_DIR) $(CHART_VALUES) > $(RENDERED_NODEPOOLS)

security: render ## Scan IaC and manifests (checkov) and git history (gitleaks)
	$(CHECKOV) --config-file .checkov.yaml
	$(GITLEAKS) git $(GITLEAKS_FLAGS) "$$(git rev-parse --show-toplevel)"

ci: fmt-check validate lint test validate-k8s security ## Run every CI check locally

help: ## List the targets
	@awk 'BEGIN { FS = ":.*## " } /^##@/ { printf "\n%s\n", substr($$0, 5) } /^[a-z][a-z0-9-]*:.*## / { printf "  %-13s %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

init-offline:
	$(TERRAFORM) init -backend=false -input=false
	$(TERRAFORM) -chdir=bootstrap init -backend=false -input=false

backend.hcl:
	@echo "backend.hcl not found: run 'make bootstrap' first." >&2; exit 1
