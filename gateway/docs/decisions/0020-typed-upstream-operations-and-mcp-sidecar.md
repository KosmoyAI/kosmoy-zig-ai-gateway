---
title: "ADR 0020: Typed Upstream Operations And The Lazy MCP Sidecar"
sidebar_label: "0020: typed upstream ops + MCP sidecar"
description: Why the overloaded wire/model/MCP request shape became typed protocols, operations, failures and attribution, and why a lazy slot-owned MCP sidecar replaces the embedded buffers.
---

# 0020: Typed Upstream Operations And The Lazy MCP Sidecar

- **Status:** Partially superseded
- **Date:** 2026-08-23
- **Owners:** Gateway team (data plane, scheduler, upstream transport, telemetry)

> The control-plane extraction supersedes this ADR's PostgreSQL migration,
> durable telemetry, metrics API and OpenAPI consequences. Those passages are
> retained as pre-extraction history. Typed attribution and the MCP sidecar
> remain active; Zig now emits attribution in usage events and Python owns
> persistence and schema evolution.

## Context

Phase 07 (audit findings SS-01..SS-06) closed the conceptual overload in the
upstream request path. `src/upstream/messages.zig` overloaded one `chat_url`
field for MCP and carried MCP-only method/header storage on every
`PreparedRequest`; `WireFormat` was used for the downstream protocol, the
upstream protocol and telemetry dispatch; telemetry attributed MCP through
model-oriented fields (an MCP request wrote the MCP server name into
`model_name`); and every `UpstreamTransfer` embedded the MCP header scratch
(16 KiB), the inline `curl_slist` node pool and the 4 KiB `mcp-session-id`
capture — ~21 KiB per slot even on gateways that never serve an MCP request
(~10.3 MiB retained for 512 idle slots per shard). The desired outcome was
narrow typed concepts that preserve separate model/MCP preparation, separate
gateway indexes and the shard-local transport.

## Decision

### Typed protocols with exhaustive compatibility (SS-01/SS-02)

The wire vocabulary gains two typed enums: `ClientProtocol`
(`openai_chat` / `anthropic_messages` / `mcp_jsonrpc`) and `UpstreamProtocol`
(`openai_chat` / `anthropic_messages` / `mcp_streamable_http`), plus the
exhaustive `validateCompatibility(client, upstream)` check. The route match
stamps the client protocol on the session; preparation derives the upstream
protocol from the compiled target and validates the pair. A mismatch is a typed
prepare failure (`invalid_request`), never a silent reinterpretation of the
body. `ProviderType` remains a provider *dialect* only — it is not expanded
into a model|mcp|agent taxonomy.

### Typed prepared operations (SS-03/SS-04)

`PreparedRequest` becomes the common `{ body, runtime_handle, metrics,
client_protocol, upstream_protocol, operation }`. `PreparedOperation` is a
union: `.model` owns the compiled `ModelTarget` (URL/auth/extra lines, upstream
protocol, provider ordinal, model attribution), the per-request cache key and
the stream flag; `.mcp` owns the compiled `McpTarget` (URL/auth, MCP server
attribution), the per-request method, cache key, stream flag and the single
owned MCP passthrough header allocation (moved from `McpRouteMeta`). The
destructor switches exactly once; the transport switches exactly once per
configuration concern (URL, method, header path, cache key, streaming, usage
parser). No MCP URL is stored in a field named `chat_url`, and model records
carry no MCP optionals.

### Typed failures and telemetry attribution (SS-05)

`forwarding_errors.Error` is replaced by the tagged `PreparationFailure`
carrying a protocol-neutral `FailureKind` (`invalid_request`, `asset_not_found`,
`unavailable`, `saturated`, `upstream_timeout`, `gateway`, `http_version`) and
an attribution. `asset_not_found` covers unknown models and unknown MCP servers
so MCP is never encoded as a model. `RequestMetrics` stores a
`TelemetryAttribution` union (`model` / `mcp` / `local`); the flusher persists a
new nullable MCP attribution field and a NOT NULL
`attribution_kind` with an attribution-shape CHECK (migration 015, additive).
MCP rows carry an empty `model_name` and a real `mcp_server_name`; a timeout is
recorded as the typed `upstream_timeout` outcome.

### Lazy slot-owned MCP sidecar (SS-06) — measured decision gate

The plan mandated measuring `@sizeOf(UpstreamTransfer)` and retained slot
memory for (A) embedded buffers vs (B) a lazy slot-owned sidecar before
selecting. Measured on Linux x86-64, ReleaseFast:

| Quantity | (A) embedded | (B) lazy sidecar |
|---|---:|---:|
| `@sizeOf(UpstreamTransfer)` | 21,072 B | 528 B |
| `@sizeOf(McpSidecar)` | — | 20,560 B |
| 512 idle slots, chat-only | 10.29 MiB/shard | 0.26 MiB/shard |
| 512 idle slots, worst-case retained | 10.29 MiB/shard | 1.51 MiB/shard |

**Selected: (B) lazy.** The sidecar is acquired on the first MCP use of a slot
(the only MCP-path heap allocation, ~20 KiB once per slot), returned to a
bounded per-shard idle pool (`max_idle_mcp_sidecars = 64`), zeroed between
requests, and freed on slot destruction or when the pool is over its cap. The
steady-state MCP header path stays zero-heap-allocation (the pooled sidecar is
re-acquired and rewritten in place), so the chat/messages throughput path is
unchanged and MCP throughput pays only the one-time acquisition. The design
bounds active sidecars at ≤ 512 (one per active MCP transfer) and retained idle
sidecars at 64/shard (~1.3 MiB max), versus ~10.3 MiB of embedded buffers on a
chat-only gateway. The frozen benchmark gates (chat/MCP throughput and p99,
pre-phase baseline) are measured post-implementation by the benchmarker on the
merged commit; the memory evidence alone satisfies the "reduce non-MCP retained
slot memory by at least the measured sidecar footprint" criterion.

## Consequences

- Byte-exact chat/messages/MCP responses are preserved (validated by the
  byte-exact wire tests); only previously-broken client/upstream protocol
  mismatches now fail at preparation.
- Persisted telemetry changes are additive (migration 015) and idempotent; MCP
  records are identifiable as MCP in durable telemetry, and the aggregate
  keeps its existing model/provider grouping (MCP volume aggregates under the
  empty model sentinel).
- `metrics` API request items expose `attribution_kind` and nullable
  `mcp_server_name`; the OpenAPI document and FE schema snapshot gain the two
  additive fields (no FE change required by this phase).
- The schema version ledger advances from 14 to 15; pre-15 databases are
  refused at startup.
