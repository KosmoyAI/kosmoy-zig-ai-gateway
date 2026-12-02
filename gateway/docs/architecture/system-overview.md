# System Overview

The gateway (`gateway/`) is the serving data plane of the Kosmoy Zig AI Gateway. It owns downstream sockets, request
preparation, upstream transfers, immutable runtime state, and bounded usage
capture. It owns no durable administration, database schema, pricing logic or
usage-query API.

Forwarding is same-protocol and never translates between protocols: OpenAI
Chat Completions requests reach only OpenAI-family providers, Anthropic
Messages requests only Anthropic providers, and MCP requests only MCP
servers. The body is forwarded byte-for-byte; for model requests the only
rewrite is the model alias splice. A model on the other protocol's endpoint is
a local 400 (`validateCompatibility` in `src/provider/types.zig`).

The complete system is composed at the repository root (`compose.yml`):

```text
Console -> FastAPI control plane -> SQLAlchemy -> PostgreSQL
                              |-> runtime outbox -> PostgreSQL NOTIFY

Zig gateway <- complete snapshot ---- FastAPI (reconciled every second)
Zig gateway -> bounded usage batches -> FastAPI -> PostgreSQL (one transaction per batch)
Zig gateway -> upstream model/MCP providers
```

## Process Boundary

The gateway starts fail-closed. It authenticates to
`GET /internal/v1/runtime-snapshot`, downloads one complete versioned snapshot,
validates every bound/reference/configuration value, compiles a catalog and
gateway registry, and only then starts serving. PostgreSQL credentials are not
part of gateway configuration. In standalone mode the same snapshot is read
from a local file instead, and the control plane is not involved at all.

A dedicated synchronization thread polls the authenticated
`GET /internal/v1/runtime-snapshot` every second and recompiles the complete
snapshot when its revision advances. The runtime-events long-poll is not
needed: snapshot fetch-and-apply is a no-op when the revision is unchanged,
so the periodic poll converges quickly and tolerates lost notifications.
Publication uses the existing prepare-then-publish operation:
the active generation changes only after the complete candidate and auth
snapshot have been allocated and validated. Failures leave the previous
generation active.

Completed request metrics enter startup-preallocated per-producer SPSC lanes.
A dedicated HTTP publisher drains at most 512 records, sends them to the
backend's internal usage endpoint, and never runs on a serving shard. The
control plane owns durable insertion, pricing and aggregation; it persists the
valid records of each batch in one transaction before acknowledging it.

## Threads

| Owner | Count | Responsibility |
|---|---:|---|
| Serving shards | configurable | Downstream epoll, sessions and shard-local libcurl transport |
| Preparation workers | configurable | Large-body parsing and preparation |
| Runtime synchronizer | 1 | Every-second authoritative snapshot fetch/build/publication |
| Usage publisher | 1 | Bounded batch delivery to the backend |
| Signal monitor | 1 | Synchronous SIGINT/SIGTERM conversion |

No serving thread calls the control plane or PostgreSQL. Cross-thread serving work
continues to carry owned bytes and identifiers, never sockets or mutable runtime
objects.

## Configuration

Required gateway environment variables with the control plane:

- `KOSMOY_GATEWAY_JWT_SECRET`
- `KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_URL` and `KOSMOY_GATEWAY_RUNTIME_EVENTS_URL`
- `KOSMOY_GATEWAY_RUNTIME_SYNC_TOKEN`
- `KOSMOY_GATEWAY_USAGE_URL` (optional: without it usage publication is off
  and completed-request records are dropped at admission)

Standalone mode needs only `KOSMOY_GATEWAY_JWT_SECRET` and
`KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_FILE`; see
[runtime state](runtime-state.md#snapshot-sources) and
[`examples/standalone/`](../../examples/standalone/README.md).

Serving limits retain their existing `KOSMOY_GATEWAY_*` names. Database, control
listener, encryption-at-rest and metrics-retention variables were removed; they
belong to the control plane (`control-plane/`).

## Deployment

`compose.yml` at the repository root is the local full-stack entry point. It
runs PostgreSQL, one FastAPI control-plane container, one Zig gateway and one
console. FastAPI waits for PostgreSQL, runs Alembic, bootstraps through
SQLAlchemy and starts its PostgreSQL notification listener inside its lifespan
before readiness succeeds. The gateway image contains no PostgreSQL client or
schema files. The compose `bench` profile adds the benchmark's services, the
Go mock provider (`mock-provider/`) and the LiteLLM and Bifrost proxies; none
of them is part of the served stack.
