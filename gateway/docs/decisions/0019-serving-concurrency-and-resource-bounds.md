---
title: "ADR 0019: Serving Concurrency And Resource Bounds"
sidebar_label: "0019: serving bounds"
description: Why every serving loop, retained resource and upstream request gained a finite bound (capacity wake, turn budgets, absolute deadline, per-target isolation, heap eviction, read-capacity meter).
---

# 0019: Serving Concurrency And Resource Bounds

- **Status:** Accepted
- **Date:** 2026-08-23
- **Owners:** Gateway team (data plane, scheduler, upstream transport)

## Context

Phase 06 (LC-01..LC-09) closed the audit gaps where serving loops, retained
resources and upstream requests lacked coherent finite bounds: a preparation
worker busy-spun when a shard completion queue was full, per-turn fairness was
piecemeal, no absolute upstream deadline existed, providers had no isolation,
output eviction scanned every session, retained read capacity was unmetered
with a disabled progress timeout, `RequestDirectory` insertion could scan all
slots, the total MCP catalog was unbounded, and fixed-max hot containers grew
mid-request.

## Decision

### Capacity wake protocol (LC-01)

`CompletionQueue` and `PreparedInbox` keep the eventfd-counter doorbell latch
(`wake_armed`). A worker whose completion push fails records the blocked state
(atomic `completion_blocked` plus a published `pending_completion_count`) and
sleeps on its doorbell instead of re-looping; the shard's
`drainPreparationResults` wakes exactly the workers with retained completions
(`notifyCompletionRetry`). The worker republishes retained completions on every
wake, and the 1 s poll timeout is the backstop for a missed wake; the eventfd
counter latch makes a spurious wake harmless. This replaces the previous
"no worker sleeps waiting for a shard" invariant — workers now sleep on
capacity, never busy-spin.

### One TurnBudget (LC-02)

`GatewayShard.Limits.turn_budget` names every event-loop work class and its
per-turn ceiling (accept 64, read 4 MiB aggregate, pipeline redispatch 32, write
records 512 / 4 MiB, prepared starts 16, local retry 16, maintenance 256 with a
persistent session-directory cursor, completion 512 / 4 MiB; the per-session
read bound is the separate `Limits.read_budget_bytes` and the per-wait event
array is the fixed `events: [128]` stack buffer). Crossing items are included;
the remainder self-wakes or stays level-triggered. Pipelined redispatches are
parked in a dedicated `redispatch_pending` list with a self-wake because their
bytes already sit in the retained read buffer.

### Absolute upstream deadline (LC-03)

Every transfer sets `CURLOPT_TIMEOUT_MS` from `upstream_deadline_ms` (default
120,000 ms, config range 1,000..900,000) before add and clears it on recycle.
`CURLE_OPERATION_TIMEDOUT` emits `.failure` with reason `.timeout`; the shard
renders a pre-head 504 (`deadline_exceeded`) and drains-then-closes
post-head. POST is never automatically retried.

### Per-compiled-target isolation (LC-04) — decision gate

Options considered:

- **A. Per-compiled-target active cap + bounded FIFO pending (selected, the
  plan's minimum).** The transport charges each active transfer to its
  `ProviderCacheId` target (`target_active`, preallocated to
  `max_distinct_targets`); `isolation_active_cap` (default 128, at most 512) queues
  excess requests into the existing bounded shard-local pending list. An
  optional per-shard token bucket (`isolation_token_rate_per_second`, 0 =
  disabled) gates admission at a configured rate.
- **B. Per-gateway weighted quotas (rejected).** Quotas keyed by the
  authenticated gateway asset are only warranted if measurements show the
  provider cap fails gateway fairness; no such evidence exists yet, so the
  complexity (a second, gateway-keyed admission dimension) is deferred to a
  follow-up gated by the benchmarker's noisy-neighbor isolation stage.
- **C. Unbounded rate limiter (rejected).** The plan's non-goal; every new
  isolation structure remains bounded and shard-local.

### Output eviction (LC-05) — decision gate

Options considered:

- **A. Intrusive max-heap keyed by `(output_bytes, session_id)` (selected).**
  Eager upserts on enqueue/release/close, provisional upsert of the offender
  before eviction, bounded storage preallocated to `max_clients_per_shard`,
  O(log clients) eviction, deterministic tie-break.
- **B. 256 fixed logarithmic byte buckets (rejected for now).** O(1)
  update/eviction but a coarser eviction granularity (bucket-level victim
  choice) and more machinery; selected only if the benchmarker shows the heap
  update cost is unacceptable. The `output_heap` unit tests pin the heap's
  invariants so a later swap is contained.

### Read capacity and progress (LC-06)

Retained downstream `read_buf.capacity` is metered per shard
(`max_read_capacity_bytes_per_shard`, default 256 MiB) with precise
reserve-before-grow; close and the idle trim release the meter, and a process
instrumentation gauge reports the aggregate. Read progress is bytes-read-only:
30 s progress timeout for partial frames, 120 s keep-alive idle for empty
buffers, separately configurable.

### Bounded directory, MCP cap, preallocation (LC-07/08/09)

`RequestDirectory.insert` is fixed open addressing bounded to 32 probes;
saturation returns `DirectoryFull` without scanning capacity. The compiled
catalog rejects a 4,097th MCP server (`max_mcp_servers = 4096`); startup/reload
rejects the candidate rather than publishing partially. Every fixed-max hot
container (session table, session directory, stalled/pending-write/redispatch
lists, output heap + position map, pending local, transport active/requests/
idle/target maps, completion and prepared lanes) is preallocated at startup;
allocation failure prevents startup, never a mid-request enqueue.

## Consequences

- Full queues sleep until capacity changes instead of spinning; per-turn
  fairness is coherent and tested; every upstream request has an absolute
  deadline; no eviction or directory path scans all admitted entries; read
  capacity and the MCP catalog are finitely metered; hot containers are
  preallocated.
- The read-idle default changed from 0 (disabled) to 120 s and a 30 s progress
  timeout was added: idle keep-alive and stalled partial-frame connections now
  close by default.
- A pre-head upstream timeout is now 504 instead of the generic 502.
- Per-gateway quotas and byte-bucket eviction remain available as measured
  follow-ups (LC-04/LC-05 decision gates).
