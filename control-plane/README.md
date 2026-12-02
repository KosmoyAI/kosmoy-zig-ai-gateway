# Control plane

FastAPI control plane of the Kosmoy Zig AI Gateway (Python package `kosmoy_control_plane`).

The relational model is defined by SQLAlchemy 2.x under `src/kosmoy_control_plane/db/models`.
Alembic is the only schema installation and migration path.

## Process lifecycle

One application process owns the API and a dedicated PostgreSQL connection that
listens for runtime notifications. FastAPI's lifespan runs `alembic upgrade head`
through Alembic's Python API, checks the database, initializes permissions and
the administrator idempotently with SQLAlchemy, then starts the listener.
`/health/ready` answers `200` once that startup has completed and PostgreSQL
answers a query through the pool; it does not check the listener connection
afterwards. Shutdown closes the listener and the bounded SQLAlchemy pool.

The image contains only the Python application and its dependencies. PostgreSQL
is a separate service; there are no migration, bootstrap, or worker sidecars.

## API and bounds

FastAPI-generated `/openapi.json` is canonical. Public management endpoints are
under `/api/v1`; Zig-only snapshot and usage transport endpoints are under
`/internal/v1` and require the runtime-sync bearer token. Runtime collections
are limited to 4,096 active providers, models, MCP servers and virtual gateways
and 256 active credentials per gateway; creating or activating a resource beyond
a bound returns `409`. Usage batches are limited to 512 records. Each record is
validated on its own: the valid ones are persisted in one transaction before the
API returns `202` with `accepted` and `rejected` counts, and an invalid record is
dropped without failing the batch. Usage quantities or costs beyond their columns
stay in `raw_usage` and the event is stored unpriced. The database pool defaults
to 10 connections with no overflow and is configurable from 1 through 64.

Runtime-affecting writes lock the singleton runtime state, create one outbox
event, and issue a PostgreSQL notification in the same transaction. The gateway
polls `/internal/v1/runtime-snapshot` every second and applies a snapshot only
when its revision advances; it does not call `/internal/v1/runtime-events`. That
long poll returns as soon as the listener sees a notification, and otherwise
rechecks PostgreSQL after 30 seconds. Secrets are encrypted at rest, omitted
from API responses and events, and gateway JWTs are returned only by credential
creation. A stored provider key or MCP header is never sent to a new host: a
patch that moves a provider (base URL or Azure resource) or an MCP server to
another origin (scheme, host and port) must supply a new key, or a new or
cleared header.
Administrator sessions and gateway API keys are signed with separate secrets:
`KOSMOY_CONTROL_PLANE_JWT_SECRET` never leaves the control plane, while the
gateway verifies API keys with its copy of
`KOSMOY_CONTROL_PLANE_GATEWAY_KEY_SECRET`, so that copy cannot mint sessions.
Startup fails if the two are equal.

Argon2 password hashing runs on a dedicated pool of at most four threads, off
the event loop, and login holds no database connection while it waits for a
hash. Failed logins are not throttled in-process: behind the console every login
arrives from the console's address, so a per-client limiter would let anyone
lock the administrator out. Rate-limit `/api/v1/auth/login` in front of the
service.

RBAC grants in this service are global: a user holds the roles in its `role_ids`
and the roles of its groups. `PUT` and `DELETE` on `/roles/{role_id}/assignments`
grant and revoke a role for a user or a group. Model-to-gateway links are represented by the gateway asset fields; frontend
navigation links are not backend resources and have no API endpoint.

A user holds the permissions of its roles and of its groups' roles.
`users.manage` and `roles.manage` never reach beyond the actor's own
permissions (`api/access.py`): acting on a user (changing, deactivating or
resetting its password) requires holding every permission that user holds, and
granting or taking away a role, a role's permissions or a group membership
requires holding every permission involved; otherwise the answer is `403`. A
change that would leave no active user holding every permission answers `409`.
A PostgreSQL advisory lock serializes access changes.

## Snapshot admission

The gateway compiles a snapshot all or nothing: if one entry fails its checks it
keeps serving the previous generation, so no later change, revocations included,
takes effect. `runtime/gateway_rules.py` ports those checks from the Zig sources
it names, and they change together. Write endpoints apply them and return `422`:
a provider config holds exactly the keys of its kind (`api_key` and `base_url`,
or `api_key`, `resource_name`, `deployment` and `api_version` for
`azure_openai`); base and MCP URLs are absolute http(s) URLs without userinfo,
query or fragment; API keys contain no control characters; an MCP header is a
complete `name: value` line; model, MCP server and gateway names are bounded in
UTF-8 bytes; a provider kind change must keep every remote a supported
combination. A patch that changes the kind drops the old kind's endpoint keys.
Secret values are checked in the handler, so the `422` never echoes them.

The snapshot lists a gateway's links only to models and MCP servers it contains,
so deactivating a linked resource removes it from its gateways. An active row
that still breaks a rule, written before the rule existed or left by concurrent
writers, is omitted with a warning naming it instead of blocking the snapshot.

## Running

The service needs PostgreSQL. From the repository root, `make up` runs the whole
stack and `make dev` runs PostgreSQL (published on `127.0.0.1:5432` with trust
authentication) plus this service with hot reload from `src/`.

Natively, with a database available:

```sh
uv sync --frozen
export KOSMOY_CONTROL_PLANE_DATABASE_URL=postgresql+asyncpg://kosmoy@127.0.0.1:5432/kosmoy
export KOSMOY_CONTROL_PLANE_JWT_SECRET=<32+ bytes>
export KOSMOY_CONTROL_PLANE_GATEWAY_KEY_SECRET=<32+ bytes, not the JWT secret>
export KOSMOY_CONTROL_PLANE_ENCRYPTION_KEY=<32+ bytes>
export KOSMOY_CONTROL_PLANE_RUNTIME_SYNC_TOKEN=<32+ bytes>
export KOSMOY_CONTROL_PLANE_BOOTSTRAP_PASSWORD=<12+ characters>
uv run kosmoy-control-plane            # http://127.0.0.1:8081, docs at /docs
```

`kosmoy-control-plane` listens on loopback only; the container image runs
uvicorn with `--host 0.0.0.0`. The bootstrap password is the initial
`administrator` password, applied only when that account is created. Every
setting is a `KOSMOY_CONTROL_PLANE_*` environment variable; see
`src/kosmoy_control_plane/config.py`.

## Checks

```sh
uv run ruff check .
uv run ruff format --check .
uv run mypy src tests
uv run pytest -q             # uses the kosmoy_test database on 127.0.0.1:5432
```

`scripts/export_openapi.py <path>` writes the OpenAPI document the console
generates its SDK from; `make openapi` at the repository root runs it.
