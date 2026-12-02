# Data Plane

The data plane is the serving path that turns a downstream HTTP request into a
provider call and streams the provider's answer back. It is implemented by a
set of **GatewayShard**s — the "fused execution shard" design. Each GatewayShard
is one thread that owns both ends of every request it serves: the downstream
client sockets *and* the shard-local `UpstreamTransport` that talks to
providers. Nothing about a request's fast path crosses a thread boundary; the
only off-thread work is optional large-body preparation. This page explains what
the data plane owns, why it is shaped the way it is, and how it keeps every byte,
queue, and deadline bounded.

**One shard, one owner.** `GatewayShard` (in `src/net/shard.zig`) is the single
owner of shard-local state. Its behavior is organized into responsibility areas
under `src/net/shard/` — `read_path.zig` (accept/read/dispatch/inline fast path),
`write_path.zig` (output budgets, eager drain, terminal commits, close, idle
scan), `admission.zig` (prepared-request admission into the transport and the
bounded pending list), `upstream_bridge.zig` (preparation completions and
   transport events, identity-gated into `write_path`), and `metrics.zig`
(per-request telemetry). Every one of those functions operates on
`*GatewayShard` on the same thread: no extra locking, no thread handoff, no
additional hot-path allocation — this is code organization only.

## What it does

A shard performs the full request lifecycle for every downstream connection it
accepts:

- **Frame.** Bytes accumulate in the connection's read buffer until a complete
  HTTP request frame is present (head terminator + declared `Content-Length`
  body). The parser distinguishes "need more bytes" from "complete frame" from
  "invalid, close silently".
- **Validate.** The request line and headers are checked strictly: only
  `HTTP/1.0` and `HTTP/1.1` are accepted, duplicate `Content-Length` is rejected
  even when the values agree, `Transfer-Encoding` is rejected outright, and
  header names/values must pass token and byte-range checks.
- **Authenticate.** For forwarded routes, the gateway key (a bearer token, or
  `x-api-key` on the Anthropic messages route) is verified against
  the current virtual-gateway auth snapshot. Authentication runs as soon as the
  head is complete — before the body arrives — so a rejected caller is answered
  with a 401 immediately and the verified gateway is cached on the connection.
- **Dispatch.** The method and path are matched against a small static route
  table. Local routes are handled synchronously on the shard. Forwarded routes
  (chat, messages, and MCP) are prepared into an upstream request and admitted
  to the shard's own transport. MCP adds a prefix match (`/mcp/{name}`) plus
  the aggregate `/mcp` form where the server name rides the `x-mcp-servers`
  header; the JSON-RPC body is never scanned or rewritten.
- **Output.** Responses and streamed chunks are queued as scatter/gather records
  and written with `writev` in an end-of-batch eager drain. Streaming chunk
  credit is returned to the paused provider only after the bytes have left the
  downstream socket.

Each connection has **one in-flight request at a time**. Once a request frame is
dispatched, epoll interest is paused so no more input is read until the response
is fully written. Pipelined requests are *buffered* — bytes after the current
frame stay in the read buffer — and **pipelining** is honored by redispatching
the next frame immediately after the previous response drains. **Keep-alive**
connections return to the reading state after a terminal drain, retaining their
buffers for reuse; idle capacity is released later by a background trim.

## What it owns

A GatewayShard owns exactly the state needed to serve its connections, nothing
more (`src/net/shard.zig`):

- one `SO_REUSEPORT` listening socket, so every shard binds the same address and
  the kernel load-balances accepts across shards without a shared accept lock;
- one epoll instance and one `eventfd` used as the **eventfd doorbell** for
  preparation workers (and shutdown and auth publication);
- every accepted client socket, plus a `ClientSession` for each: the fd, read
  buffer, output queue, state-machine position, epoll interest, the current
  request token, wire format, cached authenticated gateway and credential, and
  the shard half of per-request telemetry stamps;
- the connection bookkeeping: stalled-session ids, the pending-write drain list,
  and the per-shard queued-output byte total;
- the worker-to-shard delivery structures: the startup-allocated SPSC
  completion queue and the SPSC **prepared inbox** (one lane per preparation
  worker), plus the bounded shard-local pending-admission list that absorbs
  transient transport saturation;
- the shard-local `UpstreamTransport`: one `CURLM`, its pooled transfer slots,
  active transfer table, idle pool, header caches, and the provider connection
  cache. It is created with an inline event sink that delivers every curl event
  directly on the shard thread.

The Zig process owns no PostgreSQL connections or durable provider
configuration. A shard **never owns** the remote runtime synchronizer,
preparation worker threads or their inboxes (workers receive only a narrow
`ShardHandle` — an eventfd, the completion queue, and the prepared inbox — never
a socket or session pointer), telemetry lanes or the HTTP usage publisher, the
signal monitor or shutdown coordinator, any other shard's sockets or transports,
or a shared/global `CURLM`. Cross-thread work carries owned bytes and identifiers
only.

## Execution context

Each GatewayShard runs on its own thread. `Server` is only the coordinator: it
sizes the topology, wires each shard's transport and lane handles, starts the
threads, and then mostly disappears (`src/net/server.zig`). The signal monitor
and shutdown coordinator are likewise server-owned.

The fused loop has **one blocking call per iteration** — `curl_multi_poll` with
the shard's epoll fd as the extra wait descriptor — so any epoll readiness
(clients, listener, doorbell) wakes the shard immediately. `epoll_wait` is a
nonblocking drain. Each iteration runs four passes:

1. **Completions pass.** If the doorbell is armed, drain it, adopt any pending
   auth snapshot, and pull finished preparation results out of the completion
   queue. This runs first so a burst of socket events cannot delay a ready
   response.
2. **Transport pass.** Drive `curl_multi_perform`, collect finished transfers
   with `drainFinished`, republish the active-count snapshot, retry any
   shard-local pending admission, and drain the prepared inbox into the
   transport. Provider events are consumed synchronously by the shard-local
   sink; only preparation-local responses/errors use the completion queue.
3. **Client event dispatch.** Handle shard-owned fds first (listener accepts),
   then client errors (close), then readable sockets (read+dispatch), then
   writable sockets (resume a stalled write). A one-second maintenance scan
   closes stalled writes, trims idle buffers and re-arms a listener paused by
   descriptor exhaustion.
4. **Eager write drain.** Output produced by any earlier pass is written
   immediately with `writev`; only a socket that returns `EAGAIN` gets `EPOLLOUT`
   armed.

If any queue still has work this thread can progress on, the loop continues
without sleeping; otherwise it blocks in `curl_multi_poll` (100 ms with active
transfers, 1 s idle).

Shutdown is cooperative. `Server.stop` (or the signal monitor, or a failing
shard) publishes a shared `stopping` flag through the `ShutdownCoordinator` and
writes each shard's doorbell. Every shard observes the same release/acquire
flag, returns from the loop, and tears down in a fixed order. `SIGINT`/`SIGTERM`
are blocked before any thread spawns so every child inherits the mask; the
monitor thread owns the signalfd and converts kernel delivery into the same
ordinary stop call.

## Downstream connection lifecycle

A connection moves through a small three-state machine in
`src/net/client_session.zig` — `reading`, `queued`, `writing` — mirrored by the
epoll interest the shard holds (`reading` = `EPOLLIN | EPOLLRDHUP`, `paused` =
`EPOLLRDHUP`, `writing` = `EPOLLOUT | EPOLLRDHUP`). The shard checks the state
before acting on an event because epoll readiness can be stale: a read event may
arrive after a request was already queued, or a write event after close.

```mermaid
flowchart TD
    accTitle: GatewayShard connection state machine
    accDescr: A downstream connection moves reading, to queued when its request is dispatched and epoll interest pauses, to writing when output is produced, and back to reading after a keep-alive drain; write stalls pause on EPOLLOUT.

    Accept --> R["reading<br/>EPOLLIN | EPOLLRDHUP<br/>bytes accumulate in read_buf"]
    R -->|complete frame + dispatch| Q["queued<br/>EPOLLRDHUP only (paused)<br/>one in-flight request; upstream or inline prepare"]
    Q -->|output produced| W["writing<br/>eager drain / EPOLLOUT on EAGAIN<br/>writev output chunks"]
    W -->|terminal drained, keep-alive| R
    W -->|stream continues| W
    W -->|terminal drained, Connection: close| C[close]
    R -->|parse error / EOF / budget| C
    Q -->|client close noticed via RDHUP| C
    W -->|write idle 30 s / write error| C
    C --> C
```

**Accept.** The listener is drained with `accept4` until `EAGAIN`. A shard at
its client ceiling closes the freshly accepted fd immediately; otherwise a
`ClientSession` is registered and epoll interest is armed for reading. A failed
epoll registration closes that client and pauses accepting until the next
maintenance tick, preventing repeated failures at the epoll watch limit.
Every accepted fd consumes the per-turn budget, including clients rejected at
the session ceiling. When `accept4` fails with
`EMFILE`/`ENFILE` (descriptor limits) or `ENOBUFS`/`ENOMEM` (kernel socket
memory), the shard removes the listener's epoll interest until the next
one-second maintenance tick: pending clients wait in the kernel backlog, the
level-triggered listener cannot spin the loop, and existing connections keep
being served. At startup the process raises its soft `RLIMIT_NOFILE` to the
hard limit and prints a warning when the result is below shards ×
`max_clients_per_shard`.

**Reading.** Every readable event appends up to a read budget of bytes into the
connection's read buffer and re-attempts dispatch. When a complete frame
arrives, a small inline body is duplicated before frame consumption. A large
body detaches the frame allocation, shifts the body to its allocation base, and
retains only the pipelined suffix in new session storage before handing that
owned body to preparation. The connection then transitions to `queued`.

**Queued.** While queued, epoll interest is set to `.paused` — only `EPOLLRDHUP`
stays registered so a remote close is still noticed. This is the enforcement of
**one in-flight request per connection**: no further input is read, and no
preparation worker or transport code can touch the socket.

**Writing.** Producing output marks the connection `.writing` and queues it for
the end-of-batch eager drain; `EPOLLOUT` is *not* armed. Only when the kernel
socket buffer rejects the write does the shard arm `EPOLLOUT`, and the existing
`writeReady` path resumes it. A terminal drain finalizes telemetry, then either
closes (no keep-alive), returns to `reading` and immediately redispatches any
pipelined suffix, or — for streaming — stays `.writing` for the next chunk.

**Backpressure.** Pausing interest stops reads; the eager-drain + `EPOLLOUT`
fallback stops writes at the kernel buffer; output budgets stop the *shard* from
buffering unbounded bytes for slow readers; and streaming credit stops the
*provider* from producing faster than the client drains.

## HTTP framing and protocol rules

Framing lives in the shared HTTP module (`src/http/request.zig`), independent of
routes, providers, and configuration. The parser builds a zero-copy view over
request-line and header bytes; the body is left as a raw slice for endpoint
handling.

- **Limits.** Head bytes up to the `\r\n\r\n` terminator: 16 KiB. Declared
  `Content-Length`: 16 MiB. Accumulated connection read buffer: 16 MiB + 4 +
  16 KiB (the frame bound `max_request_bytes`), enforced before an append that
  would cross it.
- **Versions.** Only `HTTP/1.0` and `HTTP/1.1` request lines are accepted;
  anything else is invalid and the connection closes silently.
- **No `Transfer-Encoding`.** Request bodies are framed only by
  `Content-Length`. Every transfer coding is rejected — a proxy and the gateway
  must never disagree about message boundaries (request smuggling).
- **Duplicate `Content-Length` is rejected** even when the values are equal:
  different hops do not agree on every reconciliation rule, and that
  disagreement is enough to turn a second request into the first request's body.
- **`Content-Length` is `1*DIGIT`.** After optional whitespace is trimmed, the
  value must be non-empty ASCII digits; signs, digit separators (`1_0`), radix
  prefixes and internal spaces are rejected for the same smuggling reason.
- **Header hygiene.** Names must be RFC token characters; a line that starts
  with space/tab (obs-fold) is rejected; value bytes outside `\t`/printable are
  rejected; a header without a colon is rejected.
- **Keep-alive.** `HTTP/1.1` defaults to keep-alive, `HTTP/1.0` to close;
  `Connection: close` wins across repeated fields, and `Connection: keep-alive`
  is honored on `HTTP/1.0`. The decision is per frame and is re-evaluated for
  every pipelined request.

A parser error or an oversized frame closes the connection silently — no
response is generated. `null` (incomplete) keeps the bytes and waits.

## Authentication and dispatch

After framing, the method and path are matched against the static route table in
`src/api/routes.zig`. Local routes — `GET /status`, `GET /debug/memory`, and the
404 handler — are answered synchronously on the shard with a locally built
response. `/debug/memory` serves only with allocation tracking; otherwise it
answers the same 404 as an unknown path. The gateway has no mock upstream of
its own; the benchmark uses the separate mock provider in `mock-provider/`. `HEAD` on a local `GET` route returns
that route's response head (including its `content-length`) with no body;
`HEAD` on any other path, forwarded routes included, returns the 404 head with
no body and is never sent upstream, so a keep-alive client never has to skip
body bytes. Forwarded routes are
`POST /chat/completions` and its alias `POST /v1/chat/completions`, the path
OpenAI SDKs call when their base URL ends in `/v1` (OpenAI wire format, one
route), `POST /v1/messages` (Anthropic wire format), and the MCP routes `POST|GET|DELETE /mcp` and `/mcp/{name}`
(JSON-RPC wire format). The routed wire format selects the preparation adapter,
the error-body flavor (MCP errors are JSON-RPC 2.0 objects), and the
usage-parser behavior (MCP bodies are never scanned for token usage).

For the MCP aggregate `/mcp` path the server name comes from the single
`x-mcp-servers` request header (duplicates are rejected with 400); for
`/mcp/{name}` the path segment wins and the header is ignored. Both forms reach
the identical upstream. After authentication and the HTTP/1.0 check, the shard
copies the owned route metadata out of the request head
(`router.collectRouteMeta`) so it can cross the preparation boundary. For MCP
it is the `McpRouteMeta`: the server name plus the `Accept`, `Content-Type`,
`Mcp-Session-Id`, `MCP-Protocol-Version` and `Last-Event-ID` header values. For
Anthropic Messages it is the client's `anthropic-version` and `anthropic-beta`
headers (nothing is allocated when neither is present). Every collected value
is bounded at 4 KiB and must appear at most once; a missing/invalid MCP server
selector or an invalid, oversized or duplicated collected header is answered
with a route-specific 400 before the body is duplicated. The client's
`Authorization` and `x-mcp-servers` headers never travel upstream: only the
catalog auth line plus the allowlisted headers above cross.

The gateway key is the `Authorization: Bearer` token. On `POST /v1/messages`
it may instead arrive in `x-api-key`, the header the official Anthropic SDKs
send, when no `Authorization` header is present; when both are present
`Authorization` wins and `x-api-key` is ignored. A repeated `Authorization`
header, or a repeated `x-api-key` on that route, is rejected with 401, and the
4 KiB token bound applies to both. Other forwarded routes ignore `x-api-key`.
Model requests never carry client headers upstream: the provider receives only
the catalog's own auth and extra header lines.

For forwarded routes the shard uses the **head-auth fast path**: the moment the
head is complete (even before the body finishes arriving), it verifies the
gateway key and, on success, caches the resolved virtual-gateway handle on the
session. A failed authentication commits a 401 immediately without waiting for
or buffering the body. When the full frame later dispatches, the cached gateway
is moved out and used directly — the JWT is not verified twice, and keep-alive
and pipelined requests inherit the connection's cached credential id.

Authentication is snapshot-based (`src/runtime_state/registry.zig`). Each shard holds an
`AuthSlot` with one current immutable auth snapshot; the `AuthPublisher` builds a
new snapshot when gateways change, publishes it as pending, and rings the
doorbell. The shard adopts it at the top of the loop, so every request in a turn
authenticates against one consistent generation, and revoked gateways and
credentials are rejected promptly (401) without sharing a mutex on the serving
path.

A forwarded `HTTP/1.0` request is answered with **505** (HTTP Version Not
Supported) and the connection closes; local routes still serve HTTP/1.0. Bodies
at or below the inline threshold (default 8 KiB) are prepared inline on the
shard thread and admitted straight to the shard's own transport — zero thread
handoffs. Larger bodies go to a preparation worker and come back through the
completion queue.

## Downstream output and eager drain

Output is queued as `OutputChunk` records — a fixed 3-part scatter/gather unit
(`src/net/client_session.zig`). A framed streaming chunk stores its hex size
prefix in inline storage, keeps the owned body as the middle slice, and borrows
the trailing `\r\n`; no response is ever concatenated just to add chunk syntax.
A buffered response is two parts (head + body). Writes use `writev` with up to
16 iovecs per syscall, and partial writes resume from per-part offsets.

Producing output does not arm `EPOLLOUT`. `queueOutputFlush` marks the
connection `.writing` and adds it to the shard's pending-write list; at the end
of the event batch `flushPendingOutputs` writes everything it can. The drain uses
a double buffer (`pending_writes` / `pending_writes_next`) so a pipelined
redispatch that produces new output during the flush cannot alias the list being
iterated. Only a socket that returns `EAGAIN` gets `EPOLLOUT` armed, and a cached
interest mask suppresses the redundant MOD when the socket is already write-armed.

Every enqueue is charged against two budgets by `enqueueOutput`:

- **per-connection: 64 MiB** of queued output — crossing it closes that
  connection;
- **per-shard: 256 MiB** aggregate — before a crossing enqueue, the shard
  evicts the connection holding the most queued output, then rechecks; if
  eviction cannot make room, the offender closes.

These budgets are what keep a slow reader from turning an LLM stream into
unbounded memory.

## Streaming backpressure

Streaming responses use a credit window (`src/upstream/messages.zig`): a
transfer may hold **64 KiB** of outstanding bytes — **4 in-flight 16 KiB chunks**
(`initial_credit / max_chunk_bytes`). When credit is exhausted or four chunks
are unreleased, the transfer's write callback returns `CURL_WRITEFUNC_PAUSE`
and libcurl stops feeding it.

Credit is returned **only when a whole framed HTTP chunk record has fully
drained downstream**. `flushClientOutput` consumes output in write order; a chunk
releases its credit only when every part (prefix, body, suffix) has been
written. The release is a direct same-thread `transport.addCredit` on the
shard's own transport — no cross-thread routing — which reopens the window and,
if a chunk slot is also free, unpauses the transfer. Because a shard owns both
the transport and the socket, the pause/resume round trip never leaves the
thread.

## Limits and timeouts

The shard's key serving bounds (all configurable through `GatewayShard.Limits`
via environment, defaults shown):

| Bound | Default | Meaning |
|---|---:|---|
| Admitted downstream connections per shard | 65,536 | accepted fds beyond this close immediately |
| Read budget per readable event | 64 KiB | `drainClientInput` yields; level-triggered epoll re-fires the remainder |
| Write idle timeout | 30 s | a `.writing` connection with no successful write closes |
| Read progress timeout | 30 s | a `.reading` connection holding a partial request frame with no byte progress closes |
| Read idle timeout | 120 s | a `.reading` keep-alive connection with an empty buffer and no bytes closes; `.queued` streams are never subject to it |
| Idle buffer trim | 30 s | empty but oversized retained read/output capacity is released |
| Retained read capacity per shard | 256 MiB | the sum of live `read_buf.capacity`; growth beyond the bound closes the connection before append |
| Queued output per connection / per shard | 64 MiB / 256 MiB | see output budgets above |
| Inline preparation threshold | 8 KiB | bodies at or below prepare on the shard thread |
| Per-target active isolation cap | 128 | concurrent transfers to one compiled upstream target; excess requests wait in the bounded shard-local pending list |
| Epoll batch / completion budget | 128 events, 512 records / 4 MiB per turn | fairness so one burst cannot stall responses |

### Per-turn fairness

One `TurnBudget` (`GatewayShard.Limits.turn_budget`) names every work class of
the event loop and its per-turn ceiling: accepts **64**, read bytes **4 MiB
aggregate**, pipelined redispatches **32**, write records **512** / write bytes
**4 MiB**, prepared starts **16**, local pending retries **16**, maintenance
sessions **256**, and completion records **512** / bytes **4 MiB**. The
per-session read bound is the separate `Limits.read_budget_bytes`, and the
per-wait event array is the fixed `events: [128]` stack buffer in
`runUntilStopped`; neither is duplicated in `TurnBudget`. Counters reset at the
top of each turn; the item that crosses a ceiling is included, and the remainder
either stays level-triggered (accepts/reads), is swapped back into the ingress
buffer (write drain), or is parked in the shard's `redispatch_pending` list
with a self-wake (pipelined redispatches, whose bytes already sit in the
retained read buffer and would otherwise never re-fire). The maintenance scan
walks the shard's preallocated session directory with a persistent cursor, so a
full sweep is round-robin and no single turn pays an all-session scan.

### Output eviction

The per-shard output ceiling no longer scans every session for the largest
holder. `enqueueOutput` maintains an eager max-heap of live sessions keyed by
`(output_bytes, session_id)` (`src/net/output_heap.zig`), preallocated to
`max_clients_per_shard`. The offender is upserted provisionally before the
eviction loop, so the heap stays exact while victims are popped and closed;
when the offender's own entry reaches the top it is set aside (a session is
never its own victim) and reinserted after the loop, and a rejected enqueue
restores the entry to the bytes the session still holds. Eviction is
O(log clients) and deterministic (ties break on session id).

### Read capacity and progress

`drainClientInput` reserves retained `read_buf.capacity` growth before
appending (`ensureTotalCapacityPrecise`), charging a per-shard meter
(`read_capacity_bytes`) against `max_read_capacity_bytes_per_shard`; a growth
that cannot be charged closes the connection before the bytes arrive. Close and
the idle trim release the meter, which is also published to the process
instrumentation gauge. Read progress is measured by bytes read only: a
partial-frame connection uses the 30 s progress timeout and an empty-buffer
keep-alive connection uses the 120 s idle timeout.

### Startup preallocation

All fixed-max hot containers are allocated at startup and fail startup rather
than a mid-request enqueue: the session table, the session directory, the
stalled/pending-write/redispatch lists, the output heap and its position map,
the bounded local pending list, and the transport's active/request/idle/per-
target maps. `GatewayShard.setup` errdefers these back to empty states so
`Server.run`'s defer can deinit partially initialized shards safely.

The session table and the output heap's position map never grow after
startup, so the standard library never rehashes them, and removals leave
tombstones that monotonic session ids almost never reuse. Each map counts its
removals since the last rehash; once they reach a quarter of its non-live
slots, the shard loop rehashes it in place between passes (allocation-free,
O(capacity), no entry pointer live). Without this, a long-running shard's free
slots all become tombstones and every lookup miss probes the full table.

See the [limits reference](../reference/limits.md) for the full registry,
including upstream-transfer, queue, and topology bounds.

## Failure behavior

- **Parser errors, oversized frames, and read errors** close the connection
  silently — no response, no negotiation.
- **Descriptor or kernel-memory exhaustion on accept** pauses accepting until
  the next maintenance tick; it never stops the shard. A failed epoll
  registration closes the client being registered and pauses new accepts for
  the same interval; existing sessions keep serving.
- **Per-connection output budget** closes that connection; the **per-shard
  budget** evicts the largest holder first (see above).
- **Write-idle and read-idle timeouts** close the affected connection.
- **The identity gate rejects stale completions.** Every completion and
  transport event is checked before it is acted on: the event must target this
  shard, the session must still exist, and the event's token (request id +
  preparer id) must match the session's current token. A delayed event from a
  previous request — or a cancelled one whose directory tombstone was
  published — is disposed (its owned bytes freed) without touching the session.
  This is what makes descriptor reuse and keep-alive reuse safe.
- **Callback-time cancellation is deferred.** A transport sink may close the
  current session or a sibling session while handling an event. The close marks
  the affected transfer(s) cancelled, but active-array/request-map mutation and
  slot recycle wait until the direct sink callback stack has returned.
- **Upstream saturation** produces a wire-format 503 and frees the preparation
  record; a failed upstream transfer that has not yet committed a head sends a
  gateway error body, while a failure after the head drains the committed bytes
  and closes.
- **A fatal shard error** — for example a `curl_multi_poll` or `epoll_wait`
  failure — returns from the shard loop; `shardMain` reports it to the
  `ShutdownCoordinator`, which publishes the first error and wakes every other
  shard into a coordinated, ordered shutdown. `Server.run` returns that error.

## Cleanup and teardown

Closing a connection runs one path regardless of trigger (`closeSession`): the
session is removed from the table, its queued bytes are discharged from the
per-shard budget, its in-flight request is cancelled (an inline request is
removed from the local pending list or cancelled on the shard's own transport; a
  preparation-path request gets a directory tombstone plus shard-local cleanup), the
  fd is deregistered and closed, close-time telemetry is finalized, and the session
  is deinitialized.

For preparation-path transport stages, cancellation validates the shard id
encoded in the directory as part of the tombstone CAS. A wrong shard therefore
cannot cancel or trigger cleanup for another shard's prepared or active request.

Shard teardown mirrors ownership: sessions close first, then the stalled and
pending-write lists, the completion queue, local pending and prepared records,
and **the transport dies last**, because it owns the active transfers and the
connection cache that everything else references. Each remaining pooled-request
identity is terminalized as its owning session, pending/prepared record, or
transport entry is disposed. Only then do the eventfd, epoll, and listening
socket close. Server shutdown orders the cross-thread pieces: preparation
workers are joined before shard teardown invalidates the queues they hold
pointers to, auth-publisher and shutdown wake registrations are detached before
shards close their eventfds, and the process-global curl state is released only
after every shard transport is destroyed. Partial startup increments the
initialized-shard prefix immediately after `GatewayShard.init`, so any later
completion-lane, prepared-inbox, descriptor, transport, registration, or auth
wake failure unwinds only reached state in reverse order.

## Why it is designed this way

The fused-shard design exists because measurement proved that crossing a thread
boundary is the dominant cost of the forwarded path. A request that left the
shard, ran on a transport worker, and returned cost a double handoff (two SPSC
pushes and eventfd wakes); the old design served ~74k req/s forwarded versus
~340k when the same work stayed inside one shard. Fusing the socket owner and
the transport owner onto one thread removed every fast-path handoff: parse,
auth, routing, bounded inline preparation, curl admission, upstream I/O, and
downstream delivery all run on the owning shard thread. Shard-owned sockets
and shard-local `CURLM` handles were the prerequisites; the eager-write drain
and downstream budgets bound the costs that fusing exposed.

The accepted tradeoffs:

- **A per-shard single-thread throughput ceiling.** One core performs both
  downstream and upstream I/O; a very active stream consumes core time that the
  shard's other clients share. The fairness bounds (epoll batch, read budget,
  eager drain) bound each loop turn in response.
- **No cross-shard load balancing.** The kernel's `SO_REUSEPORT` hash affines a
  client to a shard for the life of the connection, so a hot connection cannot be
  migrated and shard imbalance is structural. Parallelism comes from more shards.
- **Provider connection reuse is partitioned per shard**, slightly less ideal
  than a global cache, in exchange for zero synchronization and zero handoff.
- **A fatal curl or socket error takes down the whole shard** rather than one
  transport worker, because both ends live on the same thread — hence the
  coordinated shutdown path above.

See [upstream-transport.md](upstream-transport.md) for how the provider side is
driven.

## Related pages

- [system-overview.md](system-overview.md) — process topology around the data plane.
- [request-preparation.md](request-preparation.md) — the preparation workers and the inline fast path.
- [upstream-transport.md](upstream-transport.md) — the shard-local `UpstreamTransport`.
- [runtime-state.md](runtime-state.md) — the immutable catalog and auth snapshots the shard serves from.
- [telemetry-and-lifecycle.md](telemetry-and-lifecycle.md) — metrics stamps and shutdown ordering.
- [limits](../reference/limits.md), [failures](../reference/failures.md) — bounds and failure behavior.
