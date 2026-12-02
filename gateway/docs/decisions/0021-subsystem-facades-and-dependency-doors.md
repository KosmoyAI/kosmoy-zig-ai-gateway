---
title: "ADR 0021: Subsystem Facades And Dependency Doors"
sidebar_label: "0021: subsystem facades + dependency doors"
description: Why kosmoy-gateway becomes a set of named Zig subsystem modules with an acyclic, documented dependency graph, and how the four inverted dependencies are resolved.
---

# 0021: Subsystem Facades And Dependency Doors

- **Status:** Partially superseded
- **Date:** 2026-08-23
- **Owners:** Gateway team (all subsystems)

> **Complemented by [ADR 0022](0022-facade-roots-expose-semantic-capabilities.md).**
> 0021 decides the module graph and dependency doors; 0022 decides the facade
> *surface* (facade roots expose semantic capabilities — implementation
> namespaces are private unless the namespace is a supported domain concept).
> After the narrowing pass, some 0021 examples that referenced implementation
> namespaces as facade paths (e.g. `upstream.client.*`) are superseded by the
> 0022 surface.

> The control-plane extraction later removed the `control`, `db`, and
> `telemetry_pg` facades and all gateway-owned PostgreSQL, administration,
> pricing, identity, control OpenAPI and durable telemetry behavior. References
> to those modules below are retained as pre-extraction history. The data-plane
> facade and dependency-door decisions remain active.

> The gateway has since dropped its only Zig package dependency, `zig-jwt`:
> HS256 keys are encoded and verified with the standard library, so the
> security facade has no external door and `zig build` fetches nothing.
> References to `zig-jwt` below are history.

## Context

`kosmoy-gateway` compiled almost all of `src/` through one module
(`kosmoy-gateway` lib with package `src/`). Every directory — `upstream/`,
`scheduler/`, `forwarding/`, `net/`, `db/`, `control/`, `security/`, `app/`,
`platform/`, `debug/`, `api/` implementation files — was reachable by relative
import from anywhere else, so the build graph had no doors. External
dependencies (`pg`, `zig-jwt`, curl, `openapi-embed`) were attached broadly and
nothing documented which subsystem may legally depend on which.

Four dependency inversions were confirmed in the code:

1. **api → scheduler.** `src/api/router.zig` imported
   `src/scheduler/preparation_pool.zig` to obtain the `RequestPreparer`
   contract the scheduler itself consumes.
2. **scheduler → upstream implementation file.**
   `src/scheduler/preparation_pool.zig` imported
   `src/upstream/engine/transport.zig` for `max_active_transfers` (directory
   capacity). Other consumers of transport constants outside `upstream/` were
   `src/net/shard/admission.zig` and `src/app/config.zig`.
3. **db → control.** `src/db/postgres.zig` imported
   `src/control/application/iso8601.zig` for the shared ISO-8601 and money-unit
   helpers.
4. **upstream → forwarding.** `src/upstream/messages.zig` imported
   `src/forwarding/errors.zig` to re-export `PreparationFailure`/`FailureKind`,
   and `LocalResponse` carried a `PreparationFailure`. The transport contract
   bag depended on the forwarding pipeline.

## Decision

### Facade modules and acyclic dependency doors

Each target subsystem directory becomes a named Zig module
(`kosmoy-gateway-<dir>`) whose root file is the facade re-exporting the subsystem
surface. A module package may import only inside its own directory or through
another facade, enforced mechanically by the Zig module-package rule (a
relative import may not escape the root file's directory). The legal dependency
set per facade is recorded in `docs/architecture/system-overview.md` and in
`build.zig`. Facades are comptime/source-level re-exports — no runtime
indirection is introduced.

### The four ownership decisions

1. **Preparer.** `scheduler.RequestPreparer` becomes `forwarding.Preparer`
   (`src/forwarding/preparer.zig`). The API supplies behavior
   (`forwardedChatPreparer()` returns `forwarding.Preparer`), the scheduler's
   preparation workers consume it. The function-pointer seam is the *only*
   allowed hot-path indirection and already existed; the current `prepareFn`
   takes no context pointer, and adding one is a deliberate future change.
2. **`upstream.Limits`.** A `Limits` struct on the upstream facade
   (`src/upstream/root.zig`) groups `max_active_transfers` and the
   `default/min/max_upstream_deadline_ms` bounds. The transport keeps its
   comptime constants (`max_active_transfers` sizes fixed slot arrays); the
   facade re-exports the same values, and consumers outside `upstream/` read
   through the facade. The scheduler receives its directory-capacity input as
   an explicit `PreparationPool.Config.max_active_transfers` field and no
   longer imports transport internals.
3. **Time helpers.** `src/control/application/iso8601.zig` moves verbatim to
   `src/time/iso8601.zig` (`kosmoy-gateway-time`, std-only). `db/postgres.zig`,
   the control metrics and price services import the facade.
4. **Preparation outcome types.** `Preparation`/`LocalResponse` move to
   `src/forwarding/preparation.zig`; `PreparationFailure`/`FailureKind`/
   `outcomeOfFailure` stay in `src/forwarding/errors.zig`. `src/upstream/messages.zig`
   keeps the transport contract surface (`PreparedRequest`/`PreparedOperation`,
   `RequestToken`/`RequestContext`, `ResponseHead`/`BufferedResponse`/
   `EventData`, the bounds, the catalog protocol re-exports). This is the only
   acyclic split: `forwarding → upstream` exists and `upstream → forwarding`
   does not.

### Non-goals

No OOP/DI framework, no `IService` patterns, no common/utils dumping ground, no
hot-path runtime indirection beyond the existing preparation seam, no change to
queue algorithms, threading topology or ownership semantics, no mass rename, no
locks added to simplify ownership. Phases 1-4 are behavior-preserving; the
remaining phases (5-7) land later.

### Phase 3: the memory split

`kosmoy-gateway-memory` is retired and replaced by three modules:
`kosmoy-gateway-runtime-state` (`src/runtime_state/`: catalog generations,
registry/auth snapshots, publish/install sync), `kosmoy-gateway-telemetry`
(`src/telemetry/`: `RequestMetrics` records + the bounded staging engine), and
`kosmoy-gateway-telemetry-pg` (`src/telemetry_pg/`: the flusher, the only
telemetry-family `pg` consumer). `pg` is attached only to telemetry-pg, db and
control (the lib/exe composition's inline startup pool later moved behind the
`db` facade per ADR 0022); data-plane modules that import
runtime-state or telemetry gain no database dependency. The self-contained
`memory/sys.zig` syscall helpers were not copied per module: both telemetry and
telemetry-pg route through the `kosmoy-gateway-platform` facade, which exposes the
same eventfd/clock syscalls (the copy rationale predated the facades), and the
doorbell round-trip test moved to `src/platform/linux.zig`.

### Phase 4: the data-plane facade and the api expansion

`kosmoy-gateway-net` (`src/net/root.zig`) makes the net package a named module
exposing `Server` (the production surface) plus `GatewayShard`/`ClientSession`
(testing-only, per ADR 0022); `Epoll`/`OutputHeap` and the `net/shard/*`
implementation files stay internal to the package.
`kosmoy-gateway-api` expands from `kit.zig` to `src/api/root.zig`, hosting the
router and the three forwarded wire-format adapters, so the data plane depends
on the api facade (route dispatch, per-protocol error rendering, the
preparation seam) instead of `../api/*` relative imports. No relative import in
`src/net/` or `src/api/` escapes its package. libcurl ownership stays with
`upstream`: the net module links it transitively and `net/server.zig` calls the
upstream facade's global acquire/release. Test artifacts follow the module
boundaries (Zig 0.16 test artifacts select only the rooted module's own
package); the phase-filtered re-runs root at `control_mod`.

### Phase 5: Config / Dependencies construction APIs

Long positional constructor lists are replaced by grouped construction policy
and borrowed capabilities, preserving the lifecycle vocabulary:

- `control.Service.create(allocator, Config{ port, database,
  initial_runtime_revision }, Dependencies{ registry, jwt_service, manager,
  secrets_service }, signal_mask)`. `create` keeps its name because the
  `*Service` is separately allocated for pointer stability across
  `start`/`stopAndJoin`/`destroy`. The `signal_mask` argument is the startup
  synchronous-termination-mask proof: `create` and `start` self-enforce the
  inherited-mask precondition before creating `std.Io.Threaded`/`pg.Pool` or
  spawning the control/metrics threads (same safety contract as the `db`
  facade). `Flusher.start` and `Service.start` receive the mask as an explicit
  parameter rather than storing it, so no long-lived object holds a pointer
  into a caller's (possibly stack-local) mask.
- `Server.init(allocator, Config{ port, preparation_workers, shard_count,
  limits }, Dependencies{ preparer, authenticator, telemetry{ enabled, engine },
  instrument{ enabled } })`. The preparer is stored on the Server and used at
  `run()` instead of reaching into the router; the temporal
  `setMetrics`/`setInstrument` setters are folded into the Dependencies.
  `initForTesting`/`setRunHooksForTesting` remain the explicit testing surface
  (out of the production Config). `Server.run(signal_mask)` re-verifies the
  inherited synchronous-termination mask as its first statement, before the
  preparation pool, signal-monitor or shard threads spawn.
- `scheduler.PreparationPool.init(allocator, Config, preparer)` (Phase 2) and
  the telemetry flusher's `Config` already follow the pattern; unchanged.

The composition root (`src/main.zig`) now reads in subsystem-facade terms and
constructs telemetry before the server so the engine can be wired in at
construction.

### Phase 6: shrink the root surface and narrow build.zig

`src/root.zig` is reduced to the product/application surface: the supported
subsystem facades (`api`, `catalog`, `control`, `db`, `debug`, `http`, `net`,
`provider`, `runtime_state`, `security`, `telemetry`, `telemetry_pg`,
`upstream`) plus the application concepts (`config`, `bootstrap`, the
`migrate-mcp-credentials` command). The implementation-level re-exports
(`messages`, `forward`, `curl`, `endpoints`, `secrets`, `auth`, `user_token`,
`password`, `memory`, `ClientSession`, `GatewayShard`, `Server`,
`memory_state`) are removed; `tests/all.zig`, `main.zig` and the docs read
through the facades (`api.router.*`, `security.secrets.*`,
`debug.memory.*`, `net.Server.*`, `telemetry.*`, `telemetry_pg.*`, the
`upstream` facade's direct exports, ...).

External dependencies sit on their narrowest owners: `pg` on telemetry-pg/db/
control (the lib composition's startup pool now lives behind the `db` facade);
`zig-jwt` only on security; `openapi-embed` only on control; libcurl
(`addCurl`) only on upstream and internal_tests. The exe, lib and net test
artifacts link libcurl transitively through the upstream module (verified by
`ldd` on the built executable).

### Phase 7: optional control vertical slices — skipped

No vertical-slice file move was performed. The existing `src/control/` layout
is already feature-grouped (`mcps/` and `metrics/` are vertical slices;
providers/models/gateways/pricing form a coherent application/storage/http
layering; the identity/auth cluster is a coherent top-level group), and the
control facade already exposes namespaces through `root.zig` subgroups. A
~25-30 file move would churn every intra-control relative import, the facade
root and the test block for zero dependency benefit and real regression risk.
Splitting `service.create`'s `errdefer` wiring into helpers would re-thread
allocation-failure cleanup across function boundaries without a
discoverability win. The phase is complete by decision; it was never a
benchmark prerequisite.

## Consequences

- Four inverted dependencies are gone; the build graph is acyclic and
  documented.
- `build.zig` declares nine new facade modules and attaches them to the
  top-level lib and the internal test module so the same source files compile
  in both contexts; Zig 0.16's one-module-per-file rule makes the package
  boundaries mechanically enforceable.
- Bound values are unchanged (`max_active_transfers` 512,
  `default_upstream_deadline_ms` 120,000, range 1,000..900,000); only the
  documented source and access path move to `upstream.Limits`.
- The public `kosmoy-gateway` surface is unchanged; `src/root.zig` re-exports the
  same names through the facades and is shrunk in a later phase.
