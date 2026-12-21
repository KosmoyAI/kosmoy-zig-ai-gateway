# gateway: native build and run. The full stack lives at the repository root
# (`make up`, `make dev`). Run these targets inside the Nix dev shell or with
# Zig 0.16.0 and the libcurl headers installed.

SHELL := /usr/bin/env bash
MAKEFLAGS += --no-print-directory
.DEFAULT_GOAL := help

OPTIMIZE ?= ReleaseFast
GATEWAY  := $(CURDIR)/zig-out/bin/kosmoy-gateway

.PHONY: help build run build-and-run test fmt

help: ## show this help
	@printf '%s\n' 'gateway dev commands:'
	@printf '  make %-14s %s\n' 'build'         'build the gateway ($(OPTIMIZE))'
	@printf '  make %-14s %s\n' 'run'           'run the already-built gateway with .env / .env.development loaded'
	@printf '  make %-14s %s\n' 'build-and-run' 'build, then run'
	@printf '  make %-14s %s\n' 'test'          'zig fmt --check and the full test suite'
	@printf '  make %-14s %s\n' 'fmt'           'format sources'
	@printf '%s\n' 'Full stack: make up / make dev at the repository root.'

build: ## build the gateway
	zig build -Doptimize=$(OPTIMIZE)

run: ## run the already-built gateway (loads local environment files, does not rebuild)
	@set -a; for f in .env .env.development; do [ -f "$$f" ] && . "./$$f"; done; set +a; exec "$(GATEWAY)"

build-and-run: build ## build, then run the gateway
	$(MAKE) run

test: ## formatting gate and full test suite
	zig fmt --check src tests build.zig
	zig build test -Doptimize=$(OPTIMIZE)

fmt: ## format sources
	zig fmt src tests build.zig
