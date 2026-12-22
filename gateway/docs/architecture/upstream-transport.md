# Upstream Transport

The upstream transport is the provider-facing half of every shard. Each shard
owns exactly one `UpstreamTransport`
([`src/upstream/engine/transport.zig`](../../src/upstream/engine/transport.zig)):
one libcurl **multi handle**, a pool of reusable **transfer slots** (each with
one **easy handle**), a request-id map, and the streaming callbacks that turn
provider bytes into ordered response events. The shard is a **fused execution
shard** — the same thread owns the downstream client sockets and the upstream
transport, so a request never needs a thread hop to reach the provider or to
return. This is the architectural rule that explains everything below: one
thread owns the socket at *each* end of the request, and the transport is how
that thread reaches the provider without blocking.

**Source organization.** `UpstreamTransport` remains the owner and orchestrator
of the shard-local CURLM and its active transfers. The coherent internals live
beside it under `src/upstream/engine/`: `transfer.zig` (the `UpstreamTransfer`
slot lifecycle, request CURL configuration and header-list reuse),
`transfer_pool.zig` (reusable easy-handle slot acquisition/recycle/destruction),
`callbacks.zig` (the libcurl header/write callbacks, status parse, body-allowed
policy and streaming credit), and `curl_config.zig` (libcurl option/return-code
helpers). This is code organization only: no extra locking, no dynamic dispatch,
and no per-event allocation was introduced.

Why a transport per shard instead of one global loop? A process-wide multi
handle would need cross-thread synchronization or a single hot loop for every
shard, and a dedicated transport-worker pool forced a shard→worker handoff on
every request — measured as the dominant forwarded-path cost. Keeping the
transport on the shard makes streaming credit a direct same-thread call, makes
cancellation local, and leaves the *provider* connection cache warm for exactly
the traffic that shard serves.

## One multi handle per shard

The transport is evented, not threaded. One **multi handle** (`CURLM *`,
created by `curl_multi_init`) nonblockingly drives every easy handle attached
to it; there is no per-request thread and no blocking easy call. The fused
shard loop has exactly **one blocking call per iteration**:
`curl_multi_poll` with the shard's own epoll fd passed as an extra wait
descriptor (`UpstreamTransport.poll`,
[`src/upstream/engine/transport.zig`](../../src/upstream/engine/transport.zig)).
Any epoll readiness — a client connecting, bytes arriving, a preparation worker
ringing its doorbell — wakes the shard immediately, and libcurl's own provider
sockets wake it too. `epoll_wait` is a nonblocking drain; the transport runs
`curl_multi_perform`, drains finished transfers (`drainFinished`), and admits
new work before the shard sleeps again.

`UpstreamTransport.init` installs two multi options, both set to 512, the same
value as the active-transfer cap. `CURLMOPT_MAX_TOTAL_CONNECTIONS` bounds open
connections and `CURLMOPT_MAXCONNECTS` bounds the idle cache for this one multi
handle. Neither is a process-wide provider limit.

libcurl's process-global state is a single reference count
([`src/upstream/curl.zig`](../../src/upstream/curl.zig)). `acquireGlobal` calls
`curl_global_init(CURL_GLOBAL_DEFAULT)` only on the zero-to-one transition,
under a small spinlock; `releaseGlobal` calls `curl_global_cleanup` only at
one-to-zero. `Server.run` acquires one user before creating any shard transport
and releases it only after every shard thread has joined and every
`UpstreamTransport` is destroyed — no multi handle, easy handle, or cached
connection survives global cleanup.

## Transfer slots

A **transfer slot** is the reusable unit of upstream work: a Zig
`UpstreamTransfer` object plus one easy handle, its once-installed option
policy, and at most one cached header list. Slots are created lazily on a pool
miss and recycled after every request. The **invariant configuration** is
installed exactly once per new slot (`configureInvariant`) and never reset —
`curl_easy_reset` is deliberately not called:

- HTTP/1.1 only; the method (POST/GET/DELETE) is per-request, not invariant.
- Connect timeout 5 s (`CURLOPT_CONNECTTIMEOUT_MS`) and deliberately no
  low-speed abort: libcurl applies `CURLOPT_LOW_SPEED_*` while it waits for the
  response head too, so it would fail completions that take long to produce
  their head, streams with a long silent gap and idle MCP SSE channels. The
  absolute total transfer deadline is configured per request as described
  below.
- TLS peer and hostname verification on, no redirect following, TCP keepalive
  and `TCP_NODELAY` on, no signal-based timeouts, automatic content decoding.
- `CURLOPT_SUPPRESS_CONNECT_HEADERS`: libcurl honors the proxy environment
  (`HTTPS_PROXY`, ...), and this keeps a proxy's CONNECT response out of the
  header and write callbacks, so only the provider's own status line and blank
  line set the status and complete the response head.
- The header and write callback functions, plus callback userdata, error
  buffer, and `CURLOPT_PRIVATE`, all pointing at the slot itself for its whole
  lifetime.

Per request, `configureRequest` sets only the genuinely varying options: the
URL, the **method and request body** (`configureMethod`: POST sends the owned
body via `CURLOPT_POSTFIELDS`/`POSTFIELDSIZE_LARGE`, GET is the curl default,
DELETE sets `CURLOPT_CUSTOMREQUEST = "DELETE"`), and the header list. On
recycle, `clearRequestOptions` detaches every borrowed pointer (including
`CURLOPT_POST = 0` and a cleared `CURLOPT_CUSTOMREQUEST`, so a recycled slot
can never leak a previous method) *before* the owned body is freed; if any
detach fails, the slot is destroyed rather than returned to the pool in an
unknown state.

The pool is bounded on both ends: **512 active** transfers and **512 idle**
slots. A slot is checked out before a new one is allocated, so retained slots
track observed concurrency and can never grow without bound.

## Request admission

Admission is enforced at `transport.add`, which rejects a 513th active
transfer. Saturation does not fail the request. The shard's `tryStartUpstreamTransfer`
holds the prepared request in a **bounded shard-local pending list**
(1,024 requests / 64 MiB of owned bodies) and retries after every
`drainFinished` frees a slot. When that list fills, the shard stops draining
its prepared lane, so saturation backs up into the preparation worker's bounded
pending admission (1,024 / 64 MiB), and only then does the original wire-format
503 surface. The full chain is transport cap → shard-local pending → preparation
pending admission → 503, and all four are bounded
([`src/net/shard.zig`](../../src/net/shard.zig),
[limits](../reference/limits.md)).

### Per-compiled-target isolation

Admission is two-dimensional. The transport charges every active transfer to
its compiled upstream target — the `ProviderCacheId` (`generation_id`,
`provider_ordinal`) stamped on the transfer at `begin` — in the preallocated
`target_active` map (`max_distinct_targets`). The shard's `isolationAllows`
refuses admission when `targetActiveCount` reaches `isolation_active_cap`
(default 128, configurable to 512) or when the optional per-shard token bucket
(`isolation_token_rate_per_second`, disabled at 0) is empty; such requests wait
in the bounded shard-local pending list and are retried every turn, so a hot
provider cannot starve other providers' slots or gateway fairness without
explicitly configured quotas. The per-gateway quota alternative was not
selected (see ADR 0019). `visitTargetCounts` exposes the per-target map for the
isolation decision benchmarks.

### Absolute upstream deadline

Every transfer carries an absolute total deadline: `CURLOPT_TIMEOUT_MS` is set
per request in `configureRequest` from the transport's `upstream_deadline_ms`
(default 120,000 ms, config range 1,000..900,000) and cleared back to 0 on
recycle. It is the only timer after connect: there is no low-speed or idle
abort, so a slow response head, a silent stream gap or an idle MCP SSE channel
holds its slot until data arrives or the deadline fires. When
`CURLE_OPERATION_TIMEDOUT` (the deadline or the connect timeout) completes a
transfer, `finish` emits `.failure` with reason `timeout`; the shard renders a
pre-head **504** and drains-then-closes post-head. POST is never automatically
retried.

## Connection reuse and header caching

`CURLMOPT_MAXCONNECTS = 512` bounds each shard's idle provider connections.
It must be explicit: libcurl 8.14 otherwise limits the cache to four times the
transfers running at that moment, so a brief dip closes warm connections. At
high request rates the reopened connections exhaust ephemeral ports and the
gateway answers `502`.

All easy handles of one shard attach to the same long-lived multi handle, so
libcurl freely reuses **provider connections** and TLS sessions inside that
shard's cache. Downstream keep-alive decisions do not control upstream reuse;
the cache belongs to the multi handle and is released only by
`curl_multi_cleanup`. There is no process-wide provider connection pool — the
cache is per shard by construction.

The transport never parses provider configuration at serving time; it receives
a `PreparedRequest` whose typed `PreparedOperation` (model or MCP) borrows the
URL and auth line from the immutable catalog
([request-preparation](request-preparation.md)). Each slot caches its model
header list by a `ProviderCacheId` (`generation_id` + `provider_ordinal`), so
same-provider requests reuse the same list without the engine ever
dereferencing a provider pointer. A match reuses the cached `curl_slist`; a
mismatch frees the old list and builds the new one — up to four lines:
`content-type: application/json`, the auth line, the account's optional extra
line (`anthropic-version: 2023-06-01`), and `expect:` to suppress
`Expect: 100-continue`. Lists are slot-private, so two active easy handles never
share one, and the auth line is copied by `curl_slist_append`.

An Anthropic Messages request that carries the client's `anthropic-version` or
`anthropic-beta` header does not use the cached list. The slot links a
per-request chain of at most five inline nodes (`passthrough_nodes`):
`content-type: application/json`, the auth line, the client's
`anthropic-version` (which replaces the account default) or else the account
line, the client's `anthropic-beta`, and `expect:`. The nodes point at static
lines, the borrowed catalog lines and the request's owned passthrough lines,
so building the chain allocates nothing and the cached list stays valid for
the next request. No other client header, and never the client's
`Authorization`, reaches a model provider.

**MCP header lists are never cached — and are built with zero heap
allocations.** Because the client's `Mcp-Session-Id` varies per request, MCP
requests always rebuild the list: the client's `Content-Type` when present
(falling back to `application/json` for POST), the client's `Accept` when
present, the catalog auth line when non-empty, the client's `Mcp-Session-Id`,
`MCP-Protocol-Version` and `Last-Event-ID` when present, and the trailing
`expect:`. Only those allowlisted client headers plus the catalog auth line
cross; the client's `Authorization` and `x-mcp-servers` headers never reach the
upstream. The lines are composed into a **lazy slot-owned MCP sidecar**: a heap
`McpSidecar` carrying the scratch buffer (`max_mcp_header_scratch_bytes`: the
16 KiB request-head bound, which caps the forwarded lines, plus the 1 KiB
catalog auth line and the static lines), an inline pool of seven `curl_slist`
nodes (`max_mcp_header_nodes`) and the 4 KiB response `mcp-session-id` capture
buffer. The sidecar is acquired on the first MCP use of a slot (the only heap
allocation on the MCP path — a one-time ~21 KiB charge), returned to a bounded
per-shard idle pool (`max_idle_mcp_sidecars`, default 64) on recycle, zeroed
between requests, and freed when the slot is destroyed or the pool is over its
cap, so idle sidecars retain at most 64 × 21,680 bytes (~1.3 MiB) per shard on
Linux x86-64. Each slot is 17,368 bytes (`@sizeOf(UpstreamTransfer)`), 16,480
of them the slot-owned SSE usage record scratch, so 512 idle slots retain
about 8.5 MiB per shard whether or not the gateway serves MCP.

The steady-state MCP request path performs zero heap allocations per request —
chat/messages keep their cached heap slist. The inline nodes are read-only to
libcurl for the whole transfer (the same property the cached chat slist relies
on) and are only rewritten by the next MCP `configureRequest`, after the slot
was recycled. A `headers_owned` flag distinguishes the heap chat/messages slist
from the sidecar's inline MCP pool so free paths (`prepareHeaders`,
`destroySlot`) only `curl_slist_free_all` heap lists. After an MCP list is
built the slot's cached header key is reset to the invalid sentinel, so a later
chat/messages request on the same recycled slot can never reuse the MCP list —
the shared `(generation_id, provider_ordinal)` key space collides at ordinal 0
on the common single-provider/single-MCP gateway, and reuse would send MCP auth
(or none) and the client's MCP passthrough headers to the chat upstream.
Chat/messages lists keep their existing cache-and-reuse behavior.

Remote identity is deliberately not part of this cache key. Selection has
already produced one concrete target, but connection/header reuse and isolation
remain keyed by catalog generation plus provider ordinal.

## Streaming callbacks and the event grammar

Provider responses enter through two callbacks installed once per slot.
`headerCallback` tracks the current status line, normalizes `content-type` to a
three-value enum (`application_json` / `event_stream` / `octet_stream`),
captures the upstream's `mcp-session-id` response header into the **lazy
sidecar's capture buffer** (4,096 bytes, `max_mcp_session_id_bytes`; no
per-response heap allocation; a later occurrence overwrites the buffer; only
MCP transfers hold a sidecar, so chat/messages never capture). Because the
value is copied into the downstream head, a value that is longer than the
buffer or has any byte outside visible ASCII (0x21–0x7E, the MCP session-id
alphabet) fails the transfer instead of reaching the client; an empty value
is ignored. The callback also marks headers complete at the blank line (CRLF
or bare LF) of a status ≥ 200 block. `writeCallback` enforces the size limits,
then emits body events.

The transport produces exactly one of five ordered `EventData` variants
([`src/upstream/messages.zig`](../../src/upstream/messages.zig)):

```text
buffered              non-streaming success (terminal, alone)
response_head, data*, end        streaming success
failure               any mode, any point
```

`EventSink.emit` is a synchronous, same-thread ownership transfer. The sink
consumes the event before returning; there is no queued-delivery result,
`pending_delivery`, or later `deliveryReady` acknowledgment. While a sink call
is on the stack, `sink_callback_depth` protects the transport's active array,
request map, and transfer slots from reentrant mutation.

`response_head` always precedes the first `data`. On that head event the shard
enables downstream `TCP_NODELAY` on the client socket before the head bytes are
flushed, so a streaming provider's first tokens are not held back by Nagle. A
duplicate head is ignored (its session-id borrow is simply dropped). Streaming
token usage is parsed best-effort by a slot-owned 16 KiB SSE record accumulator.
It accepts LF/CRLF framing across callback boundaries, parses only complete
`data:` records, and merges fields into the telemetry record (Anthropic splits
counters across `message_start` and `message_delta`). Overflow or malformed
records omit telemetry without affecting delivery; a buffered body is parsed
once at emit; **MCP chunks are never scanned**. An OpenAI-family stream
carries usage only when the client asked for it with
`"stream_options": {"include_usage": true}`; the gateway forwards request
bodies unchanged apart from the model alias and never adds that option, so
such a stream without it has no usage to capture (see
[telemetry-and-lifecycle](telemetry-and-lifecycle.md)). The transfer stamps the wire format onto the
request context at `begin`, so the shard can pick the right usage parser
without any provider state. The captured `mcp-session-id` value moves as a
**borrow of the slot capture buffer** into the `response_head` / `buffered`
event at the single point the event is formed and is copied into the downstream
head by `upstream/client.zig` (nothing is freed on the event path); the borrow
is valid until the event is consumed on the shard thread — the slot is only
recycled after the terminal event is consumed. Chat/messages responses never
carry one, so their heads are byte-identical to before. Only status, the
normalized content type, and the MCP session id cross downstream; no other
provider headers or trailers survive.

## Credit and backpressure

Streaming uses an explicit per-transfer **credit window** so provider bytes stop
at the window and never accumulate in memory. Each transfer starts with
`initial_credit = 64 KiB` of byte credit, accepts at most
`max_chunk_bytes = 16 KiB` per callback, and allows at most
`max_inflight_chunks = 4` emitted data events awaiting downstream release.

The write callback accepts a fragment only when credit covers it, fewer than
four chunks are in flight, the head can be emitted, and the owned duplicate can
be delivered. When the window is exhausted it returns `CURL_WRITEFUNC_PAUSE`,
so libcurl retains the fragment and replays it after resume; no bytes, credit,
or chunk count are consumed. A callback that would pause the transfer again
after resume is legal — libcurl simply replays.

Downstream, each `data` event becomes one framed HTTP chunk
(`OutputChunk.framed`) carrying `credit = body.len`. That credit is returned to
the transport **only after the complete prefix/body/suffix record has drained
from the connection's output queue** (`ClientSession.consumeOutput`
[`src/net/client_session.zig`](../../src/net/client_session.zig)), so upstream
resume is tied to real downstream progress, not to queueing. Because the
transfer and the connection share the shard thread, the shard calls
`transport.addCredit` directly (`releaseStreamCredit`,
[`src/net/shard.zig`](../../src/net/shard.zig)) — no cross-thread credit command
exists. `addCredit` caps bytes at 64 KiB (saturating), releases in-flight
chunks (saturating), and resumes a paused handle when credit is positive and
fewer than four chunks are in flight. `perform` repeats the same resume scan
before every `curl_multi_perform`, so an eligible paused handle resumes even if
its credit arrived within the shard's own processing.

```mermaid
flowchart LR
    accTitle: Streaming credit loop between libcurl and the downstream socket
    accDescr: libcurl delivers a decoded body fragment through the write callback, which emits an owned data event only when byte credit and the in-flight chunk allowance permit. The shard frames the event as one HTTP chunk and writes it downstream. Credit returns through addCredit only after the complete framed record leaves the connection output queue, which resumes the paused curl handle and lets libcurl replay the next fragment.
    C[libcurl write callback] -->|fragment ≤ 16 KiB, byte credit, < 4 chunks in flight| W[writeCallback]
    W -->|no credit or 4 chunks in flight| P[return CURL_WRITEFUNC_PAUSE]
    P -.->|fragment retained and replayed| C
    W -->|owned data event| S[shard onUpstreamEvent .data]
    S -->|OutputChunk.framed: prefix + body + suffix| Q[connection output queue]
    Q -->|writev drains complete record| R[releaseStreamCredit]
    R -->|direct addCredit: bytes + chunks| A[UpstreamTransport.addCredit]
    A -->|credit > 0 and chunks < 4| R2[curl_easy_pause CONT]
    R2 --> C
```

## Buffered responses

For a non-streaming request the same write callback appends decoded bytes to the
transfer-owned `buffered_body` instead of emitting events. Two bounds apply:
**32 MiB per response** (`max_response_bytes`) and a **256 MiB per-shard meter**
(`max_buffered_response_bytes_per_shard`) charged against actual retained
capacity before growth (`reserveBufferedCapacity`). At successful curl
completion the accumulated body is emitted once as a single terminal `buffered`
event. The shard allocates only the small HTTP head — status, normalized content
type, exact `Content-Length` — and enqueues head and body as two parts of one
output record, so **no second full-body copy** is made.

Bodyless statuses frame downstream per RFC 9110 in both modes: a 204 or 304
head carries neither `Content-Length` nor `Transfer-Encoding` (a 304 could
only repeat the unknown 200 length), and a 205 head carries
`content-length: 0`. Every other streaming head is chunked.

## Cancellation

Cancellation is routed, then local. When a session closes, the shard decides by
the token ([`src/net/shard.zig`](../../src/net/shard.zig)): an inline request
(`isInlineRequestId(request_id)`) was never cross-thread, so the shard removes it from
the local pending list or calls `transport.cancel` directly; a preparation-path
request is first tombstoned through the request directory
(`PreparationPool.cancelFromShard`), then the same local cleanup runs. A start
still queued or preparing is dropped when its worker observes that tombstone; a
request already handed to the shard cancels the active transfer.

`UpstreamTransport.cancel` finds the transfer by request id, removes it from the
active array, detaches the easy handle from the multi
(`curl_multi_remove_handle`), and recycles it without emitting a completion —
the downstream owner has gone. The exception is reentrant cancellation from an
`EventSink` callback: `cancel` sets `cancel_requested` and returns `deferred`,
leaving the current and any sibling slots indexed until the callback stack has
returned. `drainFinished` consumes CURL completion messages and then
`applyDeferredCancellations` performs those removals. Callbacks stop producing
events as soon as `cancel_requested` is visible. Stale request ids are expected
(a transfer may finish before its cancel arrives) and return `not_found`
idempotently.

## Response limits and failure

The decoded-body cap is enforced in `writeCallback` before mode selection:
`size * count` overflow, or a fragment past `max_response_bytes - total_bytes`,
stores `ResponseTooLarge` and returns zero, which fails the transfer; `finish`
emits `.failure`. Bytes for bodyless statuses (204, 205, 304) are discarded but
still counted against the cap. A non-streaming body that crosses the 256 MiB
per-shard meter fails only that transfer (`BufferedResponseBudgetExceeded`).

A `.failure` event's downstream action is decided by whether a response head has
been committed (`ClientSession.upstreamFailureAction`): **pre-commit**, no
provider head was sent, so the shard enqueues a complete gateway error (504
for a timeout, 502 otherwise);
**post-commit**, a second HTTP response is impossible, so the shard disables
keep-alive, drains already queued bytes, and closes — a chunked stream ends by
connection close and is observably truncated. Before the head, a provider
timeout (absolute deadline or low-speed abort) is the 504 described under
[Absolute upstream deadline](#absolute-upstream-deadline) and every other
failure is a 502; there is no generic 500. The curl error buffer is populated
but never surfaced, so provider or credential details never leak to clients.

At terminal completion the transfer updates the selected remote status exactly
once. A successfully delivered completed HTTP response marks it reachable. A
2xx response also folds its time to first byte (`CURLINFO_STARTTRANSFER_TIME_T`)
into the remote's smoothed latency: the first sample seeds it, and each later
one moves it by 1/8 of the difference (an integer EWMA updated with a lock-free
CAS loop). For a streaming response that is the time to the head and first
event, independent of the output length; a non-streaming provider sends its
head only after generating the whole completion, so there the sample tracks
generation time. Both kinds feed the same average, since sampling streams only
would never measure a non-streaming workload. Error statuses never feed the
latency, so a remote answering a fast 401, 404, 429 or 5xx never looks fast. A
2xx response restores quota. Quota exhaustion is recorded for an OpenAI-family
429 whose already-buffered JSON error body is at most 16 KiB and has
`error.code` or `error.type` equal to `insufficient_quota`; parsing uses 4 KiB
of fixed stack storage. Error-status responses (HTTP >= 400)
are buffered even for streaming requests — matching real provider behavior — so
a definitive 429 is classified regardless of the client's `stream` flag. A
genuine SSE stream (2xx `text/event-stream`) and generic rate-limit 429s leave
quota unchanged. Genuine curl transport failures
with no callback error mark the remote unreachable only when they happen before
the provider's complete response head (connect, TLS, send, or waiting for the
head, including the absolute deadline). Once the head arrived the provider has
answered, so a later deadline, truncation or receive error is neutral and one
long stream cannot move routing to a fallback remote. Response bounds,
allocation, resume, event delivery, cancellation, and local setup failures are
neutral. If an inconclusive transfer completion owns a recovery/latency probe, it renews
the cooldown before releasing the reservation without changing health, quota
or latency. Disposals without a transport completion (including local preparation
failure) still release the reservation immediately. Every evaluator may CAS-reserve one recovery probe to an unusable
remote once its cooldown elapses — 30 seconds after unreachability, and after
quota exhaustion quota fallback's `probe_after_seconds` or 30 seconds for
priority and latency — so neither one transport failure nor one quota response
excludes a remote permanently. The reservation belongs to the request whose
selection took it (`RemoteSelection.holds_probe`), and exactly one owner
releases it at each stage. During preparation, before any `PreparedRequest`
exists, `forwarding.prepare` owns it: its deferred release covers every local
error after selection (protocol mismatch, alias splice overflow, allocation
failure). On success it moves into `PreparedModelOperation.holds_probe`; the
transfer then releases it right after its status update, and
`PreparedRequest.deinit` releases it on every other disposal — a request
dropped before the transport (client disconnect while pending, pending
overflow, a stale prepared start, a rejected `add`) or a cancelled transfer.
Status updates never touch the reservation, so a request that does not own the
probe cannot clear another request's probe. Status updates use atomics through
a refcounted registry entry retained by the request's catalog generation, so an
old-generation completion cannot dereference freed state. No outcome
automatically retries the request.

## Ownership

Everything mutable is owned by the owning shard thread: the `UpstreamTransport`
itself, its multi handle, the active array, the request map, the transfer slots,
their easy handles, the cached header lists, the bounded idle MCP-sidecar pool,
and each slot's captured `mcp-session-id` response value (a borrow of the
sidecar capture buffer, freed by `releaseRequest` when no event moved it out).
`PreparedRequest` bodies are owned by the transfer for their lifetime and freed
by `releaseRequest`, along with the passthrough header storage (one owned
allocation inside the MCP operation, or the Anthropic header lines inside a
model operation) and a still-held model probe reservation; URLs and auth
lines are borrowed from the immutable catalog generation the request's
`RuntimeHandle` keeps alive. The slot-owned `passthrough_nodes` chain is
detached from the easy handle before that storage is freed. The
lazy `McpSidecar` is slot-owned while a transfer is active and pool-owned while
idle; `recycleTransfer` returns it to the bounded pool (zeroed), and
`destroySlot`/`deinit` free it. Provider sockets are libcurl-managed under the
multi handle — the shard never reads, writes, or closes them. Nothing is shared
across threads: cross-thread work carries owned bytes and copied identifiers
only, and the only cross-thread observation of the transport is the atomic
`active_count` snapshot. Every event still passes the **identity gate**
(`matchesToken`: shard, session, request id, and preparer id must all match)
before the shard touches a socket, and terminal events release the
preparation-path directory entry.

## Cleanup

Cleanup is pointer-safety ordering, not cosmetics. Recycle first detaches every
request-varying libcurl option while the body, slot, and header list are still
alive, then frees request-owned memory; `destroySlot` calls `curl_easy_cleanup`
*before* freeing the cached header list, in case a failed header detach left
libcurl still referencing it, and only then destroys the Zig object.
`UpstreamTransport.deinit` removes every active easy handle from the multi while
request pointers are valid, recycles them, destroys all idle slots, and calls
`curl_multi_cleanup` last to release the shard's connection cache. In
`GatewayShard.deinit` the transport **dies last** — after sessions, queues,
pending lists, and the prepared inbox have been torn down. Before destroying
those owners, teardown terminalizes every remaining preparation-path identity,
including requests indexed by the transport. `Server.run` declares global curl
cleanup before shard cleanup so LIFO defer execution destroys every shard
`CURLM` and easy handle before `curl.releaseGlobal`.

## Why it is designed this way

- **Evented, nonblocking, shard-local.** One thread drives hundreds of waiting
  transfers with no per-request thread and one blocking `curl_multi_poll` per
  loop turn. Fusing the transport into the shard removes the measured double
  handoff, makes streaming credit a direct call, and keeps cancellation local.
- **Reuse without shared state.** Slots, easy handles, and the connection/TLS
  cache are reused per shard while remaining strictly thread-owned; the bounded
  pool (512 active / 512 idle) and header-list cache keep reuse cheap and
  bounded.
- **Bounded end to end.** The 32 MiB response cap, 256 MiB buffered meter,
  bounded pending admission, and the 64 KiB / 4-chunk credit window all fail or
  pause a single transfer instead of growing memory.
- **Tradeoffs accepted.** One core now does downstream and upstream I/O, so a
  very active stream consumes shard-core time shared with other clients; the
  connection cache is partitioned per shard rather than globally optimal; a
  `curl_multi_perform`/`poll` error fails the whole shard (server-fatal) rather
  than one worker; and a provider can hold a slot until the configured absolute
  deadline, completion, cancellation, or shutdown. The measured gates are
  documented with the ADRs.

## Related pages

- [system-overview](system-overview.md) — the whole system in one picture.
- [data-plane](data-plane.md) — the downstream socket side of the same thread.
- [request-preparation](request-preparation.md) — what produces a `PreparedRequest`.
- [runtime-state](runtime-state.md) — the immutable catalog that URL and auth
  borrows live in.
- [telemetry-and-lifecycle](telemetry-and-lifecycle.md) — metrics, failure, and
  shutdown ordering.
- [limits](../reference/limits.md), [failures](../reference/failures.md) —
  reference registries.
