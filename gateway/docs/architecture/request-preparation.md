# Request Preparation

Request preparation is the work that turns a raw JSON body into something the
upstream transport can execute: parse routing fields, resolve the model against
the gateway snapshot, splice the alias, and produce a `PreparedRequest` that
borrows its URL and auth line from the immutable catalog.

That work is deliberately kept off the serving hot path. A shard thread owns
client sockets and the libcurl multi handle, and it must not stall either for
an unbounded JSON parse or a model-name splice. Large bodies therefore follow a
**prepare-then-publish** principle: the owning shard hands the body to a
preparation worker, which parses and publishes a ready-to-run request back
into the shard's bounded queues. Small bodies never pay for that handoff at
all.

## Inline vs pool

The split is decided by one bound, `inline_prepare_threshold_bytes`
([`src/app/config.zig`](../../src/app/config.zig), default 8 KiB, env
`KOSMOY_GATEWAY_INLINE_PREPARE_THRESHOLD`). In
[`GatewayShard.beginRequest`](../../src/net/shard.zig):

```text
body.len <= inline_prepare_threshold_bytes  ->  prepare inline on the owning shard thread
body.len >  inline_prepare_threshold_bytes  ->  PreparationPool.submit(job)
```

- **Inline:** the shard runs the wire adapter on its own thread
  (`prepareAndStartUpstream`) and admits the result straight into its own
  transport. Zero handoffs, zero queue entries, zero cross-thread identity.
  The request id is created with the canonical **top-bit origin marker**
  (`makeInlineRequestId`), while `preparer_id` records the owning shard's id for
  full-token stale checks. The top bit alone is the canonical origin rule, so
  terminal cleanup never touches the request directory. Local 400/404 responses
  commit immediately on the shard thread.
- **Pool:** the shard builds a `Job`, calls `submit`, and from then on only
  receives owned results back. Every prepared result returns to the **owning**
  shard (`context.shard_id`), never to a load-balanced worker.

## What preparation does

The wire adapters — [`chat.prepareBody`](../../src/api/chat.zig) for OpenAI,
[`messages.prepareBody`](../../src/api/messages.zig) for Anthropic Messages, and
[`mcp.prepareBody`](../../src/api/mcp.zig) for MCP — are thin protocol adapters.
The chat/messages preparation is protocol-independent and lives in
[`forwarding.prepare`](../../src/forwarding/prepare.zig), which returns a
semantic `Outcome`: either an owned `PreparedRequest` (`.upstream`) or a typed
`PreparationFailure` (`.local_error`) that each adapter renders into its own
wire format. The failure kind is protocol-neutral (`malformed_body`,
`invalid_request`, `body_too_large`, `endpoint_mismatch`, `invalid_header`,
`asset_not_found`, `unavailable`, `saturated`, `upstream_timeout`, `gateway`,
`http_version`); each kind has its own client-facing message, listed in
[failures](../reference/failures.md). `asset_not_found` covers both unknown
models and unknown MCP servers so MCP is never encoded as a model. Adding a new
compatible protocol means adding one adapter that reuses `forwarding.prepare`
and renders the typed failures; the pipeline is never copied.

**MCP does not reuse `forwarding.prepare`.** MCP bodies are JSON-RPC with no
server identifier and must never be scanned or rewritten, so the MCP adapter has
its own preparation contract: the routing key is the `McpRouteMeta` built on the
shard (server name from the path segment or `x-mcp-servers` header, plus the
allowlisted `Accept`/`Content-Type`/`Mcp-Session-Id`/`MCP-Protocol-Version`/
`Last-Event-ID` header values), the body
allocation moves unchanged into the `PreparedRequest`, and streaming is derived
from the `Accept` header only. MCP requests resolve to the `.mcp` operation of
the typed `PreparedOperation`; their upstream protocol is
`.mcp_streamable_http` by construction.

The shared flow is:

1. **Routing JSON scan.** [`extractRouteFields`](../../src/forwarding/route_fields.zig)
   walks only the top-level object looking for the `model` string and the
   optional `stream` boolean. It is a router's reader, not a validator
   ([`src/http/json.zig`](../../src/http/json.zig)): strings are skipped with
   full escape handling, nested objects and arrays are balanced by brackets so
   a nested `"model"` is never confused with the top-level one, and unknown
   values are forwarded byte-for-byte without semantic validation. A broken
   top-level skeleton returns `error.Malformed`, mapped to a local 400
   (`malformed_body`).
2. **Model extraction.** The model value is decoded and bounded
   (`max_model_name_bytes`); a missing, non-string, oversized, or ambiguous
   model is a 400.
3. **Stream flag.** `stream` is copied as metadata; any invalid spelling is a
   400.
4. **Model resolution and remote selection.** `gateway.resolveModel` matches the name against the
   immutable gateway snapshot. No match is a 404 ("model not found") in the
   wire format's own error envelope. The compiled evaluator selects one
   concrete remote before compatibility or alias rewriting. Priority and quota
   fallback take the first usable remote in order. Latency first explores: a
   usable remote without a measurement takes one request at a time (it
   reserves the remote's probe) until a 2xx measures it, and after an error
   response it is explored again only once the 30-second recovery cooldown
   elapsed; otherwise it selects the usable remote with the lowest smoothed
   time to first byte of 2xx responses (generation time for non-streaming
   responses, see [upstream-transport](upstream-transport.md)), falling back
   to the first usable
   remote. An unmeasured remote never wins on latency. Every evaluator skips
   unreachable and definitively out-of-quota remotes and CAS-reserves one
   deterministic recovery probe to such a remote once its cooldown elapses:
   30 seconds after unreachability, and after quota exhaustion quota
   fallback's configured `probe_after_seconds` or 30 seconds for priority and
   latency. Selection reports whether
   this request took the remote's probe; the request then owns the reservation
   like its body: a local error below releases it, and otherwise it moves into
   the prepared operation, whose transfer or destructor releases it. A request
   is never retried onto another remote.
5. **Protocol compatibility.** The routed `ClientProtocol`
   (`.openai_chat`/`.anthropic_messages`) is validated exhaustively against the
   selected provider's `UpstreamProtocol` (derived from the provider wire
   format) by `validateCompatibility`; a mismatch is a typed
   `endpoint_mismatch` prepare failure (a 400 saying the model is not served
   on this endpoint), never a silent reinterpretation of the body.
6. **Alias splice.** If the requested model differs from the selected remote's
   `upstream_model`, [`spliceModel`](../../src/forwarding/route_fields.zig) replaces
   exactly the recorded byte span of the model value (JSON-escaped into place),
   preserving every other byte of the body; growth past the request bound is a
   400 (`body_too_large`). On the no-alias path the exact owned allocation
   moves unchanged into the `PreparedRequest`.
7. **Building `PreparedRequest`.** The common part carries the owned body, the
   `client_protocol`/`upstream_protocol` pair and a **typed
   `PreparedOperation`**: `.model` (selected concrete `ModelTarget` with the borrowed
   URL, auth line, optional static `extra_header_line`, provider ordinal and
   model/remote attribution and atomic status pointer, plus the provider-only
   per-request cache key, stream flag and, for Anthropic Messages, the owned
   client `anthropic-version`/`anthropic-beta` header lines) or `.mcp`
   (compiled `McpTarget` with the borrowed URL, auth line and MCP server
   attribution, the per-request method, cache key, stream flag and the owned
   MCP passthrough header views). All catalog slices are valid for the whole
   transfer because `runtime_handle` (a clone of the gateway's catalog
   generation handle) rides inside the `PreparedRequest` and keeps the exact
   generation alive independently of the gateway snapshot. The cache key
   identifies the provider for the transfer slot's reused curl header list.

The complete shared scan contract keeps routing, providers, and HTTP as
separate modules.

## What crosses threads

### Owned-body transition contract

The frame parser produces a borrowed body view. `read_path.beginRequest`
duplicates small inline bodies before `ClientSession.consumeFrame` can compact
the read buffer. For large bodies it detaches the read-buffer allocation,
preserves the pipelined suffix in new session storage, shifts the body to the
detached allocation base, and moves that single allocation to the worker.
`forwarding.moveBody` sets the source slice to an empty sentinel when
transferring it; `freeBody` is the matching terminal helper. Inline preparation
consumes the body on every outcome. A no-alias `PreparedRequest` receives the
original allocation, while alias preparation resizes that owned allocation in
place or through allocator reallocation. After worker submission, `Start`, `PreparedStart`, and
`PreparedRequest` each hold the sole body owner in turn. The transport transfer
owns the prepared value after `begin`; `releaseRequest` frees it, and a failed
transport add reports `already_consumed` only after the transport has rolled
back its own prepared value. Stale, cancelled, saturated, worker-stop and shard
teardown paths pass their concrete payload to
`PreparationPool.terminalizeBeforeTransport`, so no path both transfers and
frees the same body.

The shard ↔ preparation-worker boundary carries **owned bytes** and **copied
scalar identity**, never connection state:

| Direction | Payload | Nature |
|---|---|---|
| shard → worker | `Job` / `Start` body | Owned allocation; the queue moves it, never copies it |
| shard → worker | `Job.route_meta` (`RouteMeta`) | ONE owned allocation per request, copied from the request head: the MCP server name + forwarded header values as contiguous views (`McpRouteMeta`), or the Anthropic passthrough header lines (`AnthropicHeaders`); freed by `submit`'s error paths, the worker's cancelled-start path, `deinitStart`, or consumed by the preparer |
| shard → worker | gateway `Handle` | Owning refcounted snapshot, consumed on every path |
| shard → worker | `RequestContext` | Copied `{ token, shard_id, session_id, keep_alive }` |
| worker → shard | `PreparedRequest.body` | Owned allocation (moved or spliced) |
| worker → shard | `PreparedOperation.mcp.header_storage` | The single owned allocation moved from `McpRouteMeta.storage` on the MCP upstream path; the forwarded header values are views into it |
| worker → shard | `PreparedOperation.model.anthropic_headers` | The owned Anthropic passthrough header lines moved from the route metadata |
| worker → shard | catalog URL/auth/model or MCP slices | Borrowed immutable catalog storage |
| worker → shard | `runtime_handle`, operation cache key | Owned generation retain / opaque key |
| worker → shard | `Completion` result | Owned local response or metadata-only error + copied `RequestContext` |

The route-metadata byte charge (`RouteMeta.ownedBytes()`: the single owned
allocation length) is counted in the worker inbox's
`max_queued_start_bytes_per_worker` budget alongside the body (`Inbox.push`
charges `body.len + routeMetaBytes()` and `drainBatch` releases the same
combined size), so request-head metadata is bounded by the same queue
accounting as the bodies.

The identities are `RequestToken {request_id, preparer_id}` and its
`RequestContext` wrapper
([`src/upstream/messages.zig`](../../src/upstream/messages.zig)). `preparer_id`
names who prepared the request (a preparation worker, or the owning shard for
an inline request); it is deliberately never a transport owner, because the
`UpstreamTransport` lives on the shard thread. **No socket, `ClientSession`
pointer, curl handle, transfer pointer, or connection state ever crosses the
boundary.** A preparation worker receives only the narrow `ShardHandle`
(`event_fd`, `completions`, `prepared_inbox`, `stop_requested`) as its
destination.

## Bounded queues

All cross-thread storage is preallocated, fixed-size, and lock-free
([`src/scheduler/bounded_queues.zig`](../../src/scheduler/bounded_queues.zig)).
Every physical lane is an SPSC ring — **bounded SPSC lanes** — with producer and
consumer indices on separate cache lines and acquire/release publication.

- **Inbox** (per shard→worker pair, one producer lane per shard): one 256-entry
  start lane. Cancellation does not enqueue a second command; the shared
  request-directory tombstone is authoritative.
- **Prepared lane** (`PreparedInbox`, per worker→shard pair, 64 entries) is the
  worker's admission path into the owning shard.
- **Completion queue** (per shard, one 256-entry lane per worker) returns only
  preparation-local responses and errors. Provider events are delivered
  synchronously by the shard-local transport and never enter this queue.

Aggregate reservations enforce the logical budgets independently of the
physical rings:

| Budget | Scope | Value |
|---|---:|---:|
| Queued starts | per worker | 4,096 |
| Queued start bytes | per worker | 64 MiB |
| Command reservation ceiling | per worker | 4,096 (`Command` has only `.start`) |
| Prepared starts awaiting admission | per worker | 1,024 |
| Pending-admission bytes | per worker | 64 MiB |
| Completion events | per shard | 8,192 |
| Worker terminal obligations before dequeue pause | per worker | 7,168 |
| Completion owned bytes | per shard | 64 MiB |
| Lane pairs | whole process | 256 |

Admission is **reservation-before-push**: the producer reserves its slot and
byte charge first, pushes only after every reservation succeeds, and rolls back
each failed reservation. A full lane therefore leaves ownership with its sole
producer — the preparation worker can retain a `PreparedStart` in its own
bounded pending state, or `submit` can release the body and gateway handle on
rejection. The consumer releases reservations only when it takes ownership.

For each submitted large request, the scheduler compares exactly two workers:
the shard-affine worker and one deterministic distinct secondary worker. It
chooses lower queued start bytes, then lower queue depth, retaining affinity on
ties. These acquire-load observations are advisory; `Inbox.push` remains the
only admission authority. A raced-full primary is retried once on the other
candidate with the same directory token and payload.

## Preparation worker loop

Each preparation worker
([`preparationMain`](../../src/scheduler/preparation_pool.zig)) blocks on its
**eventfd doorbell**, a nonblocking, close-on-exec counter. The doorbell is a
wake signal, not storage: queue content lives in the rings, and producers
publish before ringing so enqueue-before-sleep cannot be lost. The worker reads
the counter only on the poll-readability edge.

One turn:

1. Drain starts with byte fairness — at most 256 commands, 16 starts, and 1 MiB
   of start body per turn, always including the record that crosses a byte
   threshold.
2. Before preparing each start, read its directory stage. A tombstoned start is
   disposed without preparation; cancellation never depends on lane capacity.
3. A `.upstream` result goes to `admitOrPend`: stage `.transport`, push into the
   owning shard's **prepared lane**, and wake the shard's doorbell. A full
   prepared lane falls back to the worker's bounded **pending admission**
   (1,024 / 64 MiB), restaged `.pending_admission`, and is retried when the
   shard drains (`notifyAdmissionRetry` wakes only workers that actually have
   pending admission; one retry wave publishes at most 16).
4. Local 400/404 responses and preparation errors go to `completePreparation`,
   which pushes into the owning shard's **completion queue**. If that queue is
   full, the completion is retained in a bounded worker-local table and
   republished (up to 64 per turn) as slots free.

### Capacity wake protocol

A full shard completion queue no longer makes its worker busy-spin. Each
`CompletionQueue` and `PreparedInbox` keeps an eventfd-counter doorbell latch
(`wake_armed`); the owning shard publishes into the bounded lanes before ringing,
and `drainPreparationResults` calls `notifyCompletionRetry` after draining,
which wakes exactly the workers with retained completions. A worker whose push
fails records the blocked state (`completion_blocked`, an atomic flag with a
published `pending_completion_count`) and sleeps on its doorbell instead of
re-looping; on every wake `publishPreparationPending` moves the retained
completions. The 1 s poll timeout is the backstop for a missed wake; the
eventfd counter latch makes a spurious wake harmless. The prepared lane uses the
same doorbell pattern with the existing `notifyAdmissionRetry`.

## Identity and cancellation

Every pooled request owns one slot in the `RequestDirectory`
([`src/scheduler/preparation_scheduler.zig`](../../src/scheduler/preparation_scheduler.zig)).
The `request_id` is generation-stamped: its low bits select a
startup-allocated slot and its high bits carry the slot generation, so a stale
token cannot mutate a slot after removal and reuse. The 31-bit generation never
wraps: after generation `2^31-1` is removed, that slot is retired permanently;
if no other slot can be claimed, insertion returns `RequestIdExhausted`. A
request moves through
stages — `preparation`, `pending_admission`, `transport(shard_id)`, and
`cancelled` — and each transition is a CAS on the slot, with no hash map,
mutex, or serving-time allocation. `PreparationPool.terminalizeBeforeTransport`
is the single idempotent removal path for submit rollback, preparation failure,
local response, admission/setup rejection, stale prepared work, cancellation,
worker disposal, terminal transport delivery, and shard teardown.
Its `TerminalOwnership` argument also records the payload disposition: it
destroys owned `Start`, `PreparedStart`, or `Completion` values centrally, or
explicitly records payload already consumed by transport rollback, still
transport-owned pending callback-safe cancellation, or transferred to the
bounded completion queue. Insertion is fixed open addressing bounded to
**32 probes** (`max_probes`): saturation returns `DirectoryFull` without a
full-capacity scan.

Request IDs have two disjoint 63-bit payload domains defined beside
`RequestToken`: directory IDs keep bit 63 clear; inline and synthetic IDs set
it. `makeDirectoryRequestId`, `makeInlineRequestId`, and `isInlineRequestId`
are the only origin rules. Counter exhaustion returns `RequestIdExhausted`
instead of wrapping into the other domain.

Cancellation routing is by current stage:

- Request **queued, preparing, or pending admission on a worker** →
  `RequestDirectory.cancel` publishes a tombstone. The worker observes it
  before preparation, before admission retry, or when an in-progress prepare
  attempts its next stage, then frees its locally owned payload.
- Request **handed to the shard** (`.transport`) →
  `cancelFromShard` atomically validates the encoded transport shard before it
  publishes the tombstone. The owner must clean up its own prepared lane, local
  pending list, or active transfer; a foreign shard gets `wrong_shard` and
  cannot mutate the request.
- **Stale or already gone** → a safe no-op.

A completion (or transport event) is applied only after the **identity gate**:
`context.shard_id` must be this shard, `context.session_id` must still name a
live session, and both `request_id` and `preparer_id` must equal the session's
current token. Any mismatch frees the owned payload. This is why keep-alive
reuse, disconnect, delayed events, and a wrong preparer cannot deliver a stale
response onto a live socket. Cancellation itself never synthesizes a terminal
event, so it cannot race a normal completion into two terminal responses.

## What a preparation worker never owns

A preparation worker owns only its cross-thread inbound state: the inbox,
pending admission, pending completions, and the CPU time to parse a body. It
never owns a downstream socket, a `ClientSession`, a curl easy or multi handle,
a transfer slot, or any transport state. It receives the narrow `ShardHandle`
precisely so it *cannot* reach that state: the handle exposes only a doorbell,
the completion queue, the prepared inbox, and a stop flag. Sockets stay
shard-owned because only the shard thread may touch `ClientSession` state and
the `UpstreamTransport`; a preparation worker, sitting on a different thread,
can never safely mutate either.

## Failure and overload

- **Inbox full** (`error.InboxFull` from the start reservations) → `submit`
  returns `error.UpstreamSaturated` after releasing the body and gateway
  handle; the owning shard builds and commits a local 503 in the wire format's
  own envelope.
- **Pool stopped** → `error.SchedulerStopped`; the body and handle are freed.
  New work compares the shard-affine worker with one deterministic secondary
  and retries that alternate once after a raced-full admission.
- **Prepared lane full** → bounded pending admission; **pending-admission
  overflow** → the same `UpstreamSaturated` path back through the completion
  queue to a local 503.
- **Completion queue full** → bounded worker-local retention, never dropped
  ownership.
- Cancellation cannot fail because a secondary lane is full: tombstones use the
  request's already-reserved directory slot. Ordinary worker shutdown drains or
  disposes queued starts, pending admissions, and pending completions through
  the same terminalization owner.

See [failures](../reference/failures.md) and [limits](../reference/limits.md)
for the canonical ledgers.

## Why it is designed this way

- **Small bodies never leave the shard.** The 8 KiB threshold keeps the
  overwhelmingly common case at zero handoffs: no queue entry, no directory
  slot, no doorbell ring, no cross-thread identity. The top-bit inline marker
  makes terminal cleanup ignore the directory entirely.
- **Large bodies cross exactly twice and return to the owning shard.**
  shard → worker (the start) and worker → shard (the prepared start and the
  completion). Every result is routed by `context.shard_id`, so the connection
  that owns the socket always regains its request — never a load-balanced
  worker.
- **Everything is bounded.** Ring slots, per-worker start counts and bytes,
  per-worker pending admission, and per-shard
  preparation completion entries and bytes are all preallocated and enforced by
  reservations. There is no unbounded queue and no serving-time allocation on
  the handoff path.
- **Reservation-before-push keeps ownership local.** A full lane is an error
  the producer owns, so payloads are retained by the producer (or freed by
  `submit`) instead of being stranded mid-handoff.
- **Sockets never cross the boundary.** The narrow `ShardHandle` plus the
  identity gate are the entire contract: preparation workers move bytes and
  copied identifiers, while all connection and transport state stays with the
  shard thread.

## Related pages

- [system-overview](system-overview.md) — the whole system in one picture.
- [data-plane](data-plane.md) — the serving data path.
- [upstream-transport](upstream-transport.md) — what consumes a `PreparedRequest`.
- [runtime-state](runtime-state.md) — the immutable catalog and gateway snapshots.
- [telemetry-and-lifecycle](telemetry-and-lifecycle.md) — metrics and shutdown.
- [limits](../reference/limits.md), [failures](../reference/failures.md) —
  reference registries.

## Large-body handoff path

```mermaid
flowchart LR
    accTitle: Large-body preparation handoff
    accDescr: A body above the inline threshold leaves the owning shard once through the start lane, is prepared by a shard-affine preparation worker, and returns through the prepared lane to the owning shard where the transport runs. Everything is bounded SPSC lanes and owned bytes; no socket or connection state crosses threads.
    S[Owning shard] -->|Job: owned body + gateway handle + copied RequestContext| W{shard-affine preparation worker}
    W -->|full start lane| F[local 503, body and handle released]
    W -->|Inbox start lane, eventfd doorbell| P[parse routing fields, resolve model, alias splice]
    P -->|PreparedRequest| L{prepared lane full?}
    L -->|no| D[shard prepared lane]
    L -->|yes| PA[pending admission, retried on drain]
    D --> T[owning shard UpstreamTransport]
    T -->|direct synchronous event sink| G[identity gate]
    G --> O[downstream socket on the owning shard]
```
