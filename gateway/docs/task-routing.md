# Task → Context Routing

Start here. This file maps a task or concept to the owning subsystem, the
current-state architecture module to read, and the main source entry points.
Read the architecture module before the code; read the code before changing it.

The code is the source of truth for implementation detail. Architecture modules
record invariants and non-obvious rules that are not safely reconstructible from
local code alone. Git history is the record of how the system evolved.

## Routing table

| Task / concept | Subsystem | Read first | Source entry points |
|---|---|---|---|
| Downstream sockets, sessions, HTTP framing, authentication gate, output | data plane | `architecture/data-plane.md` | `src/net/server.zig`, `src/net/shard.zig`, `src/net/client_session.zig`, `src/http/request.zig`, `src/http/response.zig` |
| Local vs forwarded routes, router | data plane | `architecture/data-plane.md` | `src/api/kit.zig`, `src/api/routes.zig`, `src/api/router.zig` |
| Request preparation, inline-vs-pool, bounded queues, cancellation routing | request preparation | `architecture/request-preparation.md` | `src/net/shard/read_path.zig`, `src/scheduler/preparation_pool.zig`, `src/scheduler/bounded_queues.zig`, `src/scheduler/preparation_scheduler.zig` |
| Upstream transport, transfers, streaming, deadlines | upstream | `architecture/upstream-transport.md` | `src/upstream/engine/transport.zig`, `src/upstream/engine/transfer.zig`, `src/upstream/engine/transfer_pool.zig`, `src/upstream/messages.zig` |
| Runtime catalog, generations, model resolution, provider compilation | runtime | `architecture/runtime-state.md` | `src/runtime/catalog.zig`, `src/runtime_state/registry.zig`, `src/runtime_remote/root.zig`, `src/provider/account.zig` |
| Control plane: authn, RBAC, providers/models/gateways/MCP CRUD, pricing | control plane (Python) | `../../control-plane/README.md` | `../../control-plane/src/kosmoy_control_plane/api/`, `services/`, `repositories/`, `db/models/`, `alembic/` |
| Metrics, publisher, durable usage, pricing, shutdown/lifecycle | telemetry + control-plane usage ingestion | `architecture/telemetry-and-lifecycle.md` | `src/telemetry/records.zig`, `src/telemetry/metrics.zig`, `src/telemetry_http/root.zig`, `../../control-plane/src/kosmoy_control_plane/workers/usage.py` |
| Process/environment configuration | process | `architecture/system-overview.md` | `src/app/config.zig`, `src/app/bootstrap.zig` |
| Limits and bounds | reference | `reference/limits.md` | enforced in the subsystem named per row |
| Failure behavior | reference | `reference/failures.md` | failure paths named per row |

## Subsystem facades

Each subsystem directory is a named Zig module whose facade root
(`src/<dir>/root.zig`) re-exports the surface (ADR 0021,
`decisions/0021-subsystem-facades-and-dependency-doors.md`). Prefer importing
the facade, not implementation files, from outside a subsystem package:

| Facade | Root | Notes |
|---|---|---|
| `kosmoy-gateway-platform` | `src/platform/root.zig` | syscall wrappers, `ShardId`/`SessionId`/`Fd`/`SocketAddress` |
| `kosmoy-gateway-time` | `src/time/iso8601.zig` | ISO-8601 + money helpers |
| `kosmoy-gateway-debug` | `src/debug/root.zig` | dev allocator tracker |
| `kosmoy-gateway-runtime-state` | `src/runtime_state/root.zig` | catalog generations, registry/auth snapshots, publish/install sync |
| `kosmoy-gateway-telemetry` | `src/telemetry/root.zig` | `RequestMetrics` records + staging `MetricsEngine` |
| `kosmoy-gateway-telemetry-http` | `src/telemetry_http/root.zig` | bounded usage publisher; no database dependency |
| `kosmoy-gateway-runtime-remote` | `src/runtime_remote/root.zig` | authenticated snapshots and event-driven publication |
| `kosmoy-gateway-security` | `src/security/root.zig` | jwt/auth |
| `kosmoy-gateway-upstream` | `src/upstream/root.zig` | messages/curl/client/engine + `Limits` |
| `kosmoy-gateway-forwarding` | `src/forwarding/root.zig` | prepare/errors/preparation/preparer/route_fields |
| `kosmoy-gateway-scheduler` | `src/scheduler/root.zig` | preparation pool + bounded queues |
| `kosmoy-gateway-api` | `src/api/root.zig` | kit + router + chat/messages/mcp adapters |
| `kosmoy-gateway-net` | `src/net/root.zig` | data plane: Server/GatewayShard/ClientSession (shard/* internal) |

## Load lazily

A local task needs only its subsystem module. Load a second module only when
the task crosses that boundary. Never load the full documentation set for a
local change.
