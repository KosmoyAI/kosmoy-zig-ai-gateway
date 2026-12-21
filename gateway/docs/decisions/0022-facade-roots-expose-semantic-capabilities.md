---
title: "ADR 0022: Facade Roots Expose Semantic Capabilities"
sidebar_label: "0022: facade roots expose semantic capabilities"
description: Why the subsystem facade roots expose domain capabilities rather than mirroring implementation file/directory namespaces, and which namespaces are public domain concepts versus private implementation.
---

# 0022: Facade Roots Expose Semantic Capabilities

- **Status:** Partially superseded
- **Date:** 2026-08-23
- **Owners:** Gateway team (all subsystems)

> The control-plane extraction supersedes the `control`, `db`, `telemetry_pg`,
> at-rest secrets, PostgreSQL startup loader, administrative API, pricing and
> OpenAPI portions of this facade inventory. They are retained as pre-extraction
> history. Current Zig runtime state comes from FastAPI snapshots and usage is
> published over HTTP.

## Context

ADR 0021 gave every subsystem directory a named Zig facade module
(`kosmoy-gateway-<dir>`) with acyclic, legal dependency doors. It did **not** shape
the facade *surface*: each facade root was built by wholesale re-export of the
implementation file namespaces, so the public surface of most facades still
mirrored the file/directory layout instead of exposing the subsystem's domain
capabilities.

The rule this ADR records (the narrowing mandate, 2026-08-23):

> Facade roots expose **domain capabilities** (types, functions, configs, bound
> values, ownership contracts), not file/directory structure. The test is: does
> the facade merely mirror file namespaces? Implementation module namespaces are
> private unless the namespace itself is a supported domain concept (for example
> `upstream.messages` — the shared transport contract bag — or `api.router` —
> the routing + preparation seam).

A complete export audit (`main` at `1824ae7`) established the per-facade
consumer facts. The pass is comptime/source-level only: no runtime behavior
change, no bound changes, no queue/threading/ownership changes, and the build
graph doors from ADR 0021 stay enforced.

## Decision

### The surface rule

Each facade root exposes the subsystem's semantic capabilities directly.
Implementation namespaces are private unless the namespace itself is a
supported domain concept. The narrowed public surface per facade:

| Facade root | Public surface (after narrowing) | Internalized / narrowed |
|---|---|---|
| `upstream` | `messages` namespace (shared transport contract bag); direct `Limits`, `UpstreamTransport`, `LifecycleProbe`, `max_buffered_response_bytes_per_shard`, `buildBufferedHead`, `buildStreamingHead`, `finalChunk`, `acquireGlobal`, `releaseGlobal` | `client`, `curl`, `engine`, `c` namespaces; `UpstreamTransferPoolStats`. Raw libcurl is never exposed. |
| `scheduler` | Direct `PreparationPool`, `RequestContext`, `Completion`, `CompletionQueue`, `PreparedStart`, `PreparedInbox`, `completionOwnedBytes`, `max_lane_pairs`, `max_pending_admissions`, `max_pending_admission_bytes` | `preparation_pool`, `bounded_queues`, `preparation_scheduler` namespaces; `Job`, `RequestToken` |
| `control` | Direct `Service` (with its `Config`/`Dependencies`/`create` contract) | All ~20 implementation sub-namespaces (`service`, `runtime`, `metrics`, `mcps`, `context`, `respond`, `validate`, `permissions`, `bootstrap`, `refresh_tokens`, `control_auth`, `auth_endpoints`, `users`, `groups`, `roles`, `authz`, `lockout`, `openapi`, `application.*`, `storage.*`, `http.*`) |
| `net` | Direct `Server` (production); `GatewayShard` + `ClientSession` **testing-only** | `Epoll`, `OutputHeap`; the `net/shard/*` implementation files (already internal) |
| `telemetry` | Direct `RequestMetrics`, `MetricsEngine`, `TelemetryAttribution`, `Outcome`, `TokenUsage`, `initProcessIdentity`, `processInstanceId`, `parseUsage`, `requestedAtMs`, `flush_idle_kick_ns` | `records`/`metrics` namespaces |
| `telemetry_pg` | Direct `Flusher`, `max_flush_threads` | `flusher` namespace |
| `db` | Direct `Config`, `WriterLease`, `enforceSchemaVersion`, `readRuntimeRevision`, `bumpRuntimeRevision`, `buildCatalog`, `buildGatewayRegistry`, `buildGatewayCandidates`, `GatewayBuild`, `RuntimeSnapshot`, `loadRuntimeSnapshot`; kept `repositories` (shared pure-SQL rows) + `mcp_credential_migration` (product command) | `postgres` namespace; `latest_schema_version` |
| `api` | `router` namespace (routing + preparation seam); narrow `chat`/`messages`/`mcp` namespaces (the three protocol-adapter domain concepts); 13 kit re-exports as **documented back-compat** | `kit`, `routes`, `status`, `debug` namespaces |
| `forwarding` | Direct `Preparation`, `FailureKind`, `outcomeOfFailure`, `Preparer`, `Outcome`, `LocalResponse`, `PreparationFailure`; `prepare` namespace (kept narrow) | `errors`, `preparation`, `preparer`, `route_fields` namespaces |
| `security` | `jwt`, `auth`, `secrets`, `user_token`, `password` namespaces (each a supported domain concept, all consumed); direct `Authenticator`, `Service` | `max_token_bytes`, `min_secret_bytes`; **FUTURE SPLIT** (secrets out of the identity bundle) documented below |
| `platform` | `linux`, `process_signals`, `types` namespaces; direct `SocketAddress`; direct `Fd`/`ShardId`/`SessionId` (identity types) | `address` namespace; the direct syscall/signal re-exports (`monotonicNs`, `eventfd`, `wake`, `drainEventFd`, `close`, `read`, `write`, `ignoreSigPipe`, `TerminationSignalMask`, `terminationSet`, `terminationSignalsBlocked`) |
| `debug` | `memory` namespace; direct `Tracking` | direct `Stats`, `ProcessInfo`, `Snapshot`, `snapshot` |
| `runtime_state` | `catalog` and `sync` namespaces (consumed by telemetry/telemetry-pg and control runtime sync); direct `RuntimeManager`, `RuntimeHandle`, `VirtualGateway`, `Handle`, `Registry`, `GatewayBuild`, `AuthSlot`, `AuthPublisher`, `max_gateways`, `max_models_per_gateway`, `max_mcps_per_gateway`, `max_name_bytes` | `registry` namespace; direct `Generation`, `AuthSnapshot`, `Credential`, `AssetSet`, `max_credentials_per_gateway`, `max_id_bytes` |

`src/root.zig`'s facade exports stay unchanged in shape (13 facade names +
application surface): narrowing happens inside each facade root, so the public
`kosmoy.*` paths keep resolving.

### Testing-only surface: `net.GatewayShard` / `net.ClientSession`

`GatewayShard` and `ClientSession` remain exported from `kosmoy-gateway-net`
**only** because the public test suite (`tests/all.zig`) references them; they
are not general application APIs. **FUTURE SPLIT candidate:** move them to an
internal test-only surface. They stay exported in this pass to avoid churning
the 99-test suite.

### Future split candidate: `security.secrets`

The `secrets` namespace (at-rest config encryption) is a supported domain
concept and stays in `kosmoy-gateway-security`. A future pass may split it into its
own facade (`kosmoy-gateway-secrets`) to narrow `db`'s transitive graph: `db` only
needs `secrets` (dropping `zig-jwt` and `http` from `db`'s door set). This is
cosmetic for net/control and is **not executed in this pass**.

### Documented deviation: platform identity types

The audit classified the direct `Fd`/`ShardId`/`SessionId` platform re-exports
as "unused as direct". They are not: 60+ sites resolve
`types.Fd`/`types.ShardId`/`types.SessionId` through the whole-module alias
`const types = @import("kosmoy-gateway-platform")`, which binds the root's direct
exports. They are therefore kept (with a doc comment) and only the genuinely
unused direct syscall/signal re-exports were removed.

### `app/bootstrap` startup pool moves behind the `db` facade

The only inline `pg` consumer in `lib_mod`'s package was
`app/bootstrap.zig`'s startup pool. It now lives behind the `db` facade as
`db.loadRuntimeSnapshot` (size-1 pool, `application_name =
"kosmoy-gateway-startup-snapshot"`, 10 000 ms auth timeout, one REPEATABLE READ
READ ONLY transaction, schema certification, runtime-revision consistency,
commit-only-after-registry-build with rollback-on-error — all preserved
verbatim). The signal-mask proof (`signal_mask.requireForThreadCreation()`) is
now **self-enforced inside `db.loadRuntimeSnapshot`** before any pool/thread
creation, so every direct caller of the db capability is safe; the
`app/bootstrap.zig` caller-side check is kept as deliberate defense-in-depth.
`lib_mod` drops `pg`; `pg` is attached only to telemetry-pg/db/control.

## Consequences

- Consumers read subsystem *capabilities* instead of file/directory structure;
  `main.zig` composes concepts (`kosmoy.telemetry.MetricsEngine`,
  `kosmoy.db.WriterLease`, `kosmoy.telemetry_pg.Flusher`, ...).
- Implementation namespaces can still move/refactor without churning the public
  surface; the facade test blocks keep every colocated package test active.
- All changes are comptime/source-level: no runtime behavior change, no bound
  changes, no new allocations/locks/queue hops, no hot-path indirection beyond
  the pre-existing preparation seam. Dependency doors from ADR 0021 are
  unchanged and stay enforced.
- See [ADR 0021](0021-subsystem-facades-and-dependency-doors.md) for the module
  and dependency-door decisions this ADR complements (the module graph vs. the
  surface rule).
