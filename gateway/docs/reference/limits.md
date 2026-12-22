# Limits Reference

This reference describes the current remote-control-plane gateway. PostgreSQL,
administrative HTTP, schema migration and pricing limits belong to the control plane (`control-plane/`);
the Zig process has no database pool or control listener.

## Runtime synchronization

| Limit | Scope | Result at the limit |
|---:|---|---|
| 256 MiB | Complete runtime snapshot response or snapshot file | Candidate is rejected; the last published generation remains active |
| 4,096 | Providers, models, MCP servers, or virtual gateways in one snapshot | Candidate is rejected |
| 16 / 65,536 | Remotes per model / model-remote identities retained process-wide | Candidate is rejected; status-registry exhaustion requires restart |
| 0..32,767 | Model remote position; remotes sort by position then id | Candidate is rejected outside the range |
| 4,096 | Model or MCP bindings on one gateway | Candidate is rejected |
| 256 | Active credentials on one gateway | Candidate is rejected |
| 1 second | Authoritative complete-snapshot reconciliation interval (remote), or snapshot-file change check (file) | Snapshot fetch/apply no-ops when the revision is unchanged; an unchanged file is not re-read |
| 5 seconds | Snapshot connect timeout | Fetch fails and the last generation remains active |
| 30 seconds | Snapshot total request timeout | Fetch fails and the last generation remains active |

Runtime HTTP and compilation run only on the dedicated synchronizer thread.
Serving shards never call the control plane or PostgreSQL.

## Usage transport

| Limit | Scope | Result at the limit |
|---:|---|---|
| 512 records | One off-path usage publication batch | Remaining records stay in bounded lanes for a later turn |
| 16 KiB | Exact compact UTF-8 JSON bytes transmitted as `raw_usage` per request | Observation is marked `overflow`; response delivery is unchanged |
| 250 ms | Idle publisher wake interval | A partial batch is sent |
| 5 attempts | One usage batch; waits of 250, 500, 1,000 and 2,000 ms between attempts | The batch is dropped and counted; a 4xx other than 408/429 drops it after the first attempt |

Usage admission remains drop-not-fail: exhausted telemetry capacity can lose a
metric after its retry policy, but never changes the forwarded request result.
Only the provider usage subtree is emitted; request/response bodies, provider secrets, and authorization values are not.

## Request and transport bounds

| Limit | Scope |
|---:|---|
| 16 KiB | Request header bytes |
| 4 KiB | One forwarded client header value: MCP `Accept`, `Content-Type`, `Mcp-Session-Id`, `MCP-Protocol-Version`, `Last-Event-ID`; Anthropic `anthropic-version`, `anthropic-beta`. A longer, duplicated or control-byte value is a local 400 |
| 4 KiB | Upstream `mcp-session-id` response value; a longer value fails the transfer |
| 17,472 bytes / 7 lines | MCP upstream header scratch and inline nodes per sidecar (request-head bound + 1 KiB catalog auth line + static lines) |
| 16 MiB | Declared or rewritten request body |
| 128 | JSON routing nesting depth |
| 64 MiB | Queued output per downstream connection |
| 256 MiB | Queued output or retained read capacity per serving shard |
| 512 | Active upstream transfers per shard |
| 512 | Open provider connections per shard, and idle provider connections retained for reuse |
| 256 MiB | Buffered non-streaming response capacity per shard |
| 32 MiB | Decoded response bytes per transfer |
| 16 KiB | One streaming callback fragment |
| 16 KiB | Incomplete SSE usage record retained per streaming transfer; overflow omits usage telemetry only |
| 64 KiB / 4 chunks | Outstanding streaming byte/chunk credit per transfer |
| 5 seconds | Provider connect timeout |
| 120 seconds default (1..900 seconds) | Absolute provider request deadline, `KOSMOY_GATEWAY_UPSTREAM_DEADLINE_MS`; the only timer after connect (no low-speed or idle abort) |
| 1 probe / 30 seconds | In-flight recovery probe per unreachable remote, and per out-of-quota remote under priority or latency; quota fallback uses its `probe_after_seconds` (1..3,600) for quota |

## Scheduler and topology bounds

| Limit | Scope |
|---:|---|
| 1..65,535 | Configured serving shards or preparation workers |
| 256 | Maximum shard/preparation lane pairs |
| 4,096 requests / 64 MiB | One preparation-worker input queue |
| 1,024 requests / 64 MiB | One pending transport-admission queue |
| 128 | Default active transfers per compiled upstream target |
| 65,536 | Clients per serving shard |
| 1 second | Accept pause after descriptor or kernel socket-memory exhaustion (until the next maintenance tick) |
| 1/4 of non-live slots | Removals (tombstones) in a shard's session table or output-heap position map before an in-place rehash |

Every downstream socket and shard-local libcurl multi handle has exactly one
owning shard. Cross-thread queues carry owned bytes and identifiers and remain
bounded by the values above.

## Identity and authentication

| Limit | Scope |
|---:|---|
| 4 KiB | Gateway key JWT (`Authorization: Bearer`, or `x-api-key` on `POST /v1/messages`) |
| 64 bytes | Gateway and credential identity strings |
| 256 bytes | Gateway display names |
| 32 bytes | Minimum HS256 signing secret |
| 1,024 / 2,048 / 32 bytes | Decoded JWT header / claims / signature buffers |
