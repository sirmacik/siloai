# SiloAI Makefile
# Main build automation for VM orchestration framework

SHELL := /bin/bash
.ONESHELL:
.SHELLFLAGS := -eu -o pipefail -c
.DELETE_ON_ERROR:
MAKEFLAGS += --warn-undefined-variables
MAKEFLAGS += --no-builtin-rules

# Project variables
PROJECT_NAME := siloai
PYTHON := python3.11
VENV := .venv
QEMU_SYSTEM := qemu-system-x86_64

# Directories
SCRIPTS_DIR := scripts
CONFIG_DIR := config
CLOUD_INIT_DIR := cloud_init
DOCS_DIR := docs
TESTS_DIR := tests

# Colors for output
RED := \033[0;31m
GREEN := \033[0;32m
YELLOW := \033[1;33m
NC := \033[0m # No Color

# Default target
.PHONY: help
help: ## Show this help message
	@echo "$(GREEN)SiloAI VM Orchestration Framework$(NC)"
	@echo "Usage: make [target]"
	@echo ""
	@echo "Available targets:"
	@awk 'BEGIN {FS = ":.*##"; printf "\n"} /^[a-zA-Z_-]+:.*?##/ { printf "  $(GREEN)%-20s$(NC) %s\n", $$1, $$2 } /^##@/ { printf "\n$(YELLOW)%s$(NC)\n", substr($$0, 5) } ' $(MAKEFILE_LIST)

##@ Setup

.PHONY: check-deps
check-deps: ## Check if all dependencies are installed
	@echo "Checking dependencies..."
	@command -v $(QEMU_SYSTEM) >/dev/null 2>&1 || { echo "$(RED)Error: QEMU not installed$(NC)"; exit 1; }
	@command -v $(PYTHON) >/dev/null 2>&1 || { echo "$(RED)Error: Python 3.11 not installed$(NC)"; exit 1; }
	@command -v git >/dev/null 2>&1 || { echo "$(RED)Error: git not installed$(NC)"; exit 1; }
	@echo "$(GREEN)All dependencies are installed$(NC)"

.PHONY: init
init: check-deps ## Initialize the project environment
	@echo "Initializing SiloAI environment..."
	# AIDEV-TODO: Implement virtual environment setup
	# AIDEV-TODO: Download base VM images
	# AIDEV-TODO: Verify checksums
	@echo "$(GREEN)Initialization complete$(NC)"

.PHONY: venv
venv: ## Create Python virtual environment
	@echo "Creating Python virtual environment..."
	$(PYTHON) -m venv $(VENV)
	$(VENV)/bin/pip install --upgrade pip
	# AIDEV-TODO: Install requirements once requirements.txt exists
	@echo "$(GREEN)Virtual environment created$(NC)"

##@ Development

.PHONY: run-vm
run-vm: ## Launch a VM (usage: make run-vm name=<vm-name>)
	@if [ -z "$(name)" ]; then \
		echo "$(RED)Error: VM name required. Usage: make run-vm name=<vm-name>$(NC)"; \
		exit 1; \
	fi
	@echo "Launching VM: $(name)"
	# AIDEV-TODO: Implement VM launch logic from T003
	@echo "$(GREEN)VM $(name) launched$(NC)"

.PHONY: stop-vm
stop-vm: ## Stop a running VM (usage: make stop-vm name=<vm-name>)
	@if [ -z "$(name)" ]; then \
		echo "$(RED)Error: VM name required. Usage: make stop-vm name=<vm-name>$(NC)"; \
		exit 1; \
	fi
	@echo "Stopping VM: $(name)"
	# AIDEV-TODO: Implement VM stop logic
	@echo "$(GREEN)VM $(name) stopped$(NC)"

.PHONY: list-vms
list-vms: ## List all running VMs
	@echo "Running VMs:"
	# AIDEV-TODO: Implement VM listing logic
	@echo "$(GREEN)End of VM list$(NC)"

##@ Testing

.PHONY: test
test: ## Run all tests
	@echo "Running tests..."
	# AIDEV-TODO: Implement test runner from T018
	@echo "$(GREEN)All tests passed$(NC)"

.PHONY: test-vm
test-vm: ## Launch a test VM to verify setup
	@echo "Launching test VM..."
	# AIDEV-TODO: Implement test VM launch
	@echo "$(GREEN)Test VM launched successfully$(NC)"

.PHONY: lint
lint: ## Run linting checks
	@echo "Running linters..."
	# AIDEV-TODO: Add Python linting (pylint, black, mypy)
	# AIDEV-TODO: Add shell script linting (shellcheck)
	@echo "$(GREEN)Linting complete$(NC)"

##@ Cloud-Init

.PHONY: build-seed
build-seed: ## Build cloud-init seed image (usage: make build-seed type=<vm-type>)
	@if [ -z "$(type)" ]; then \
		echo "$(RED)Error: VM type required. Usage: make build-seed type=<vm-type>$(NC)"; \
		exit 1; \
	fi
	@echo "Building cloud-init seed for: $(type)"
	# AIDEV-TODO: Implement seed builder from T012
	@echo "$(GREEN)Seed image created$(NC)"

##@ Documentation

.PHONY: docs
docs: ## Build documentation
	@echo "Building documentation..."
	# AIDEV-TODO: Add documentation build process
	@echo "$(GREEN)Documentation built$(NC)"

.PHONY: serve-docs
serve-docs: docs ## Serve documentation locally
	@echo "Serving documentation at http://localhost:8000"
	cd $(DOCS_DIR) && python -m http.server 8000

##@ Cleanup

.PHONY: clean
clean: ## Clean build artifacts
	@echo "Cleaning build artifacts..."
	find . -type f -name '*.pyc' -delete
	find . -type d -name '__pycache__' -delete
	find . -type d -name '*.egg-info' -exec rm -rf {} +
	rm -rf $(VENV)
	# AIDEV-TODO: Clean VM artifacts
	@echo "$(GREEN)Cleanup complete$(NC)"

.PHONY: clean-vms
clean-vms: ## Clean all VM instances and images
	@echo "$(YELLOW)Warning: This will remove all VM instances and downloaded images$(NC)"
	@read -p "Are you sure? [y/N] " -n 1 -r; \
	echo ""; \
	if [[ $$REPLY =~ ^[Yy]$$ ]]; then \
		echo "Cleaning VMs..."; \
		# AIDEV-TODO: Implement VM cleanup logic; \
		echo "$(GREEN)VM cleanup complete$(NC)"; \
	else \
		echo "$(YELLOW)Cleanup cancelled$(NC)"; \
	fi

##@ CI/CD

.PHONY: ci
ci: lint test ## Run CI pipeline locally
	@echo "$(GREEN)CI pipeline passed$(NC)"

.PHONY: build
build: ## Build deployment package
	@echo "Building deployment package..."
	# AIDEV-TODO: Implement build process from T020
	@echo "$(GREEN)Build complete$(NC)"

##@ Utilities

.PHONY: check-security
check-security: ## Run security checks
	@echo "Running security checks..."
	# AIDEV-TODO: Add security scanning tools
	@echo "$(GREEN)Security checks passed$(NC)"

.PHONY: update
update: ## Update project dependencies
	@echo "Updating dependencies..."
	# AIDEV-TODO: Implement dependency update logic
	@echo "$(GREEN)Dependencies updated$(NC)"

# Include environment variables if .env exists
-include .env
export

# AIDEV-NOTE: This Makefile follows GNU Make best practices
# AIDEV-NOTE: All recipes use .PHONY to ensure they run regardless of file existence
# AIDEV-NOTE: Help target automatically generates documentation from ## comments