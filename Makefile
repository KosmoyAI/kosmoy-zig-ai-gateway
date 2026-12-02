# Kosmoy Zig AI Gateway: one-command local stack.
#
# Requirements: Docker with Compose v2. Nothing else is needed to run the stack;
# Python 3 runs the stack helpers and benchmark (wrk runs in a container).

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

COMPOSE ?= docker compose
COMPOSE_DEV := $(COMPOSE) -f compose.yml -f compose.dev.yml
COMPOSE_ALL := $(COMPOSE) --profile bench

.PHONY: help env up up-source build down clean logs ps info dev bench bench-vs-litellm bench-vs-bifrost bench-vs-all bench-mock bench-mock-vs-all openapi check

help: ## Show available commands
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  make %-10s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

env: ## Create .env with generated secrets, or add the ones an existing .env lacks
	@./scripts/gen-env.sh --add-missing

up: env ## Start the stack, building the images from this checkout when they are missing
	$(COMPOSE) up -d --wait --remove-orphans
	@./scripts/stack-info.sh

up-source: env ## Rebuild every image from this checkout, then start the stack
	$(COMPOSE) up -d --build --wait --remove-orphans
	@./scripts/stack-info.sh

build: env ## Build all images from source, the bench mock provider included
	$(COMPOSE_ALL) build

down: ## Stop the stack and keep the database volume
	$(COMPOSE_ALL) down --remove-orphans

clean: ## Stop the stack and DELETE the database volume
	$(COMPOSE_ALL) down --remove-orphans --volumes

logs: ## Follow the logs of every service
	$(COMPOSE_ALL) logs --follow --tail=100

ps: ## Show service status
	$(COMPOSE_ALL) ps

info: env ## Print the endpoints and the administrator login
	@./scripts/stack-info.sh

dev: env ## PostgreSQL on :5432 plus a hot-reloading control plane, for native gateway/console work
	$(COMPOSE_DEV) up -d --build --wait postgres control-plane
	@echo "control plane: http://127.0.0.1:8081 (reloading from ./control-plane/src), postgres: 127.0.0.1:5432"

bench: env ## Benchmark POST /chat/completions through the stack with the provider set in .env
	$(COMPOSE) build gateway
	$(COMPOSE) up -d --wait --remove-orphans
	COMPOSE="$(COMPOSE)" python3 scripts/bench.py

bench-vs-litellm: env ## bench, plus the same load through a LiteLLM proxy on the same provider, model and key
	$(COMPOSE) build gateway
	$(COMPOSE) up -d --wait --remove-orphans
	COMPOSE="$(COMPOSE)" KOSMOY_BENCH_COMPARE=litellm python3 scripts/bench.py

bench-vs-bifrost: env ## bench, plus the same load through a Bifrost gateway on the same provider, model and key
	$(COMPOSE) build gateway
	$(COMPOSE) up -d --wait --remove-orphans
	COMPOSE="$(COMPOSE)" KOSMOY_BENCH_COMPARE=bifrost python3 scripts/bench.py

bench-vs-all: env ## bench, plus LiteLLM Python and Bifrost on the same provider
	$(COMPOSE_ALL) build gateway
	$(COMPOSE) up -d --wait --remove-orphans
	COMPOSE="$(COMPOSE)" KOSMOY_BENCH_COMPARE=litellm,bifrost python3 scripts/bench.py

bench-mock: env ## bench against the Go mock provider from this checkout; no provider values needed
	$(COMPOSE_ALL) build gateway mock-provider
	$(COMPOSE) up -d --wait --remove-orphans
	COMPOSE="$(COMPOSE)" KOSMOY_BENCH_UPSTREAM=mock python3 scripts/bench.py

bench-mock-vs-all: env ## bench-mock, plus LiteLLM Python and Bifrost on the same mock
	$(COMPOSE_ALL) build gateway mock-provider
	$(COMPOSE) up -d --wait --remove-orphans
	COMPOSE="$(COMPOSE)" KOSMOY_BENCH_UPSTREAM=mock KOSMOY_BENCH_COMPARE=litellm,bifrost python3 scripts/bench.py

.PHONY: bench-release
bench-release: env ## Compare Zig, LiteLLM Python and Bifrost; KOSMOY_BENCH_RUST=true opts into Rust
	bash scripts/bench-release.sh

openapi: ## Re-export the control-plane OpenAPI document and regenerate the console SDK
	@./scripts/sync-openapi.sh

check: env ## Validate the compose files and scripts without starting anything
	$(COMPOSE_ALL) config --quiet
	$(COMPOSE_DEV) config --quiet
	bash -n scripts/*.sh
	python3 -m py_compile scripts/*.py
	python3 -m unittest discover -s scripts/tests -v
	python3 scripts/check-public-evidence.py
