# Agent Guide

This repository contains every component of the Kosmoy Zig AI Gateway. Read
this file first, then the `AGENTS.md` of the component you are changing.
Prefer the smallest correct change, keep resource use bounded, and do not trade
correctness for unmeasured performance.

## Layout

| Path | Responsibility |
|---|---|
| `gateway/` | Zig data plane: downstream sockets, request preparation, protocol handling, upstream transport, immutable runtime state, bounded usage capture |
| `control-plane/` | FastAPI control plane: authentication and RBAC, users, groups, roles, providers, models, pricing, MCP servers, virtual gateways and credentials, SQLAlchemy models and Alembic migrations, runtime snapshot publication, durable usage |
| `console/` | Next.js management UI generated from the control-plane OpenAPI document |
| `mock-provider/` | Go mock upstream for the benchmark: OpenAI chat completions, buffered and streamed, deterministic bodies, delays chosen by URL; compose profile `bench` only, never part of the served stack |
| `compose.yml`, `Makefile`, `scripts/` | The local full stack and the benchmark |

## Architecture

The request path and the configuration path are deliberately separate:

```text
Browser -> Console -> Control plane -> PostgreSQL
                          |-> runtime outbox -> PostgreSQL NOTIFY

Gateway <- complete runtime snapshot (revision-gated) <- Control plane
Gateway -> bounded usage batches -> Control plane -> PostgreSQL (one transaction per batch)
Gateway -> upstream model or MCP provider
```

### Gateway boundary

The Zig process owns serving only. It:

- authenticates data-plane gateway credentials;
- resolves models and MCP servers from immutable runtime generations;
- handles downstream sockets, request parsing and model splicing, streaming and
  upstream I/O (it does not translate between OpenAI and Anthropic formats);
- consumes complete runtime snapshots from the control plane, or from a local
  file in standalone mode;
- publishes bounded usage batches off the serving path.

It never connects to PostgreSQL, runs migrations, parses durable configuration,
or exposes an administrator API. Serving shards never call the control plane.
Do not add administrative APIs, PostgreSQL access, schema migrations or durable
configuration to the gateway. Read `gateway/AGENTS.md` and the owning
`gateway/docs/architecture/` page before changing gateway code.

### Control plane boundary

The control plane is the source of truth for:

- administrator authentication and RBAC;
- users, groups, roles and permissions;
- providers, models, pricing, MCP servers, virtual gateways and credentials;
- SQLAlchemy models and Alembic migrations (the only schema path; they run in
  the application lifespan);
- runtime revisions, snapshots and outbox publication;
- usage ingestion, pricing snapshots and metrics queries over durable events.

The public API is under `/api/v1`. The gateway-only transport is under
`/internal/v1`, uses the runtime-sync bearer token, and is excluded from the
OpenAPI document.

### Console boundary

The exported OpenAPI document is canonical. The console commits an exact
snapshot at `console/openapi/control-plane.json` and generates the fetch SDK,
the TanStack Query options (`console/src/lib/api/generated/`) and the UI limits
(`console/src/lib/api/limits.ts`) from it. Components use generated operations
only: no handwritten CRUD clients, endpoint strings or generic request hooks.
Token storage, refresh coordination and error presentation stay handwritten.

When the control-plane contract changes:

```sh
make openapi
```

Commit the control-plane change, the snapshot and the generated code together.

### Wire fixtures

`gateway/tests/fixtures/` holds the canonical provider wire vectors, pinned by
their `manifest.json`; the gateway test suite verifies the pins. Update the
vectors and the manifest together.

### Usage semantics

Gateway telemetry is best-effort until the control plane accepts a batch: the
`/internal/v1/usage-events` endpoint persists the valid records of every batch in
one transaction before returning 202 and drops, and counts, the invalid ones.
Bounded lane pressure or exhausted HTTP retries may drop records without
changing request outcomes; event UUIDs make retries idempotent.

Pricing is snapshotted when an event is persisted, so later price changes do
not rewrite historical cost unless a rebuild is requested. Metrics count
gateway failures and downstream HTTP statuses of 400 or greater as errors.

Control-plane integration tests use the dedicated `kosmoy_test` database. Never
point destructive fixtures at the development `kosmoy` database.

## Local stack

```sh
make up      # generate .env or add secrets it lacks, build the images when missing, start, wait for health
make dev     # PostgreSQL on :5432 and a hot-reloading control plane for native work
make bench-mock   # seed bench-provider/model/gateway for the Go mock provider (compose profile `bench`), wrk it directly and through the gateway; no provider values needed
make bench-mock-vs-all  # bench-mock plus the same load through LiteLLM and Bifrost on the same mock
make bench   # the same against the provider set by KOSMOY_BENCH_* in .env
make bench-vs-litellm   # bench plus the same load through a LiteLLM proxy (compose profile `bench`) on the same provider
make bench-vs-bifrost   # bench plus the same load through a Bifrost gateway (compose profile `bench`); bench-vs-all runs both
make down    # stop, keep data
make clean   # stop, delete the database volume
```

| Service | URL |
|---|---|
| Console | `http://127.0.0.1:3000` |
| Gateway | `http://127.0.0.1:8080` |
| Control plane | `http://127.0.0.1:8081` |
| PostgreSQL (`make dev` only) | `127.0.0.1:5432` |
| Mock provider (while a `make bench-mock` run lasts) | `http://127.0.0.1:18080` |

The default administrator is `administrator` with the password in `.env`.
Existing administrator passwords are never overwritten at startup.

`make bench-mock` needs no configuration. `make bench` needs the three
`KOSMOY_BENCH_*` provider values in `.env`; `.env.example` documents them and
`scripts/bench.py` names the missing one. Provider keys and upstream model ids
stay in `.env`, never in the repository.

## Validation

Run the checks of every component you touched.

Gateway (inside its Nix dev shell, or with Zig 0.16 and libcurl headers):

```sh
cd gateway
zig fmt --check src tests build.zig
zig build test -Doptimize=ReleaseFast
```

Control plane (needs PostgreSQL on 127.0.0.1:5432 with trust auth, `make dev`):

```sh
cd control-plane
uv sync --frozen
uv run ruff check .
uv run ruff format --check .
uv run mypy src tests
uv run pytest -q
```

Console:

```sh
cd console
npm ci
npm run check:generated
npm run check:registry
npm run test:registry
npm run test:pricing
npm run test:session
npm run test:proxy
npm run lint
npm run typecheck
npm run build
```

Mock provider (Docker builds and tests it; with Go 1.27 installed,
`gofmt -l . && go vet ./... && go test -race ./...` in `mock-provider/`):

```sh
docker compose --profile bench build mock-provider
```

Stack:

```sh
make check
```

## Working rules

- Never commit credentials, `.env` files or generated build state.
- Documentation is current-state only; history lives in Git. Update the owning
  document when behavior, ownership or a lifecycle changes.
- No backward compatibility unless asked.
