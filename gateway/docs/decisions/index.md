---
title: Technical Decisions
sidebar_label: Overview
description: The context and tradeoffs behind the gateway's architecture.
---

# Technical decisions

Architecture decision records (ADRs) explain choices that cannot be understood
from code alone. They are especially valuable when a common or generally sound
solution is a poor fit for the gateway's concurrency, ownership, latency, or resource
constraints.

## Decision index

| ADR | Status | Decision |
|---|---|---|
| [0019](0019-serving-concurrency-and-resource-bounds.md) | Accepted | Every serving loop, retained resource and upstream request gained a finite bound: capacity-wake doorbell protocol, one coherent TurnBudget with cursors, an absolute upstream deadline (504 pre-head), per-compiled-target isolation with a bounded FIFO pending list, heap-based output eviction, a per-shard read-capacity meter with progress timeouts, 32-probe directory saturation, a 4,096-server MCP catalog cap, and startup preallocation of fixed-max containers. |
| [0020](0020-typed-upstream-operations-and-mcp-sidecar.md) | Partially superseded | Typed protocols, prepared operations, failures, attribution and the lazy MCP sidecar remain active. Database and durable telemetry consequences were superseded by control-plane extraction. |
| [0021](0021-subsystem-facades-and-dependency-doors.md) | Partially superseded | Data-plane subsystem facades and legal dependency doors remain active. The extracted control, database and durable telemetry modules are retained only as historical context. |
| [0022](0022-facade-roots-expose-semantic-capabilities.md) | Partially superseded | Semantic facade narrowing remains active for the data plane. PostgreSQL, administrative and durable telemetry surfaces were superseded by control-plane extraction. |
| [0023](0023-health-readiness-deferred.md) | Accepted | Generic health/readiness remains deferred; local `GET /status` is intentionally narrow and performs no dependency probes. |

## Statuses

| Status | Meaning |
|---|---|
| Accepted | Implemented or approved as the current direction. |
| Partially superseded | Some consequences are historical; the ADR identifies which decisions remain active. |

An ADR should be added when a change affects:

- Thread or resource ownership.
- A module dependency boundary.
- Backpressure, cancellation, or bounded resource policy.
- Serving-time database or configuration access.
- Protocol or upstream transport strategy.
- A performance tradeoff that future maintainers may otherwise "simplify."
