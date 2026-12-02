const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("kosmoy-gateway-platform").linux;
const types = @import("kosmoy-gateway-platform");
const client_session = @import("../client_session.zig");
const output_heap = @import("../output_heap.zig");
const tombstones = @import("../tombstones.zig");
const http = @import("kosmoy-gateway-http");
const http_response = http.response;
const messages = @import("kosmoy-gateway-upstream").messages;
const transport_mod = @import("kosmoy-gateway-upstream");
const forwarding_errors = @import("kosmoy-gateway-forwarding");
const chat = @import("kosmoy-gateway-api").chat;
const messages_api = @import("kosmoy-gateway-api").messages;
const mcp = @import("kosmoy-gateway-api").mcp;
const admission = @import("admission.zig");
const metrics = @import("metrics.zig");
const read_path = @import("read_path.zig");
const shard_mod = @import("../shard.zig");
const GatewayShard = shard_mod.GatewayShard;

// Downstream output path: output budgeting, eager write drain, terminal
// commits, session close and the idle scan. All functions operate on
// `*GatewayShard` and run on the owning shard thread.

// Commit a terminal response to a session: enqueue the owned chunk (if
// any), adopt the keep-alive policy (if provided), mark the stream ending,
// and schedule the eager write drain. On any failure the session is
// closed; a failed enqueue releases the chunk's owned parts inside
// enqueueOutput. The write deadline is preserved when the session is
// already writing so a long-running stream keeps its original stalled-write
// budget.
pub fn commitTerminal(shard: *GatewayShard, allocator: std.mem.Allocator, session: *client_session.ClientSession, session_id: types.SessionId, chunk: ?client_session.OutputChunk, keep_alive: ?bool) void {
    if (chunk) |owned_chunk| enqueueOutput(shard, allocator, session, session_id, owned_chunk) catch {
        closeSession(shard, allocator, session_id);
        return;
    };
    if (keep_alive) |ka| session.keep_alive = ka;
    session.stream_ending = true;
    queueOutputFlush(shard, allocator, session, session_id);
}

pub fn failBeforeHead(shard: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, keep_alive: bool) void {
    const session = shard.sessions.getPtr(session_id) orelse return;
    const response = errorBody(session.client_protocol, .gateway, allocator, keep_alive) catch {
        closeSession(shard, allocator, session_id);
        return;
    };
    commitTerminal(shard, allocator, session, session_id, .owned(response, 0), keep_alive);
}

// Pre-head 504 for an absolute-deadline timeout. Rendered per wire
// format like every other gateway-local failure.
pub fn failDeadline(shard: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, keep_alive: bool) void {
    const session = shard.sessions.getPtr(session_id) orelse return;
    const response = errorBody(session.client_protocol, .upstream_timeout, allocator, keep_alive) catch {
        closeSession(shard, allocator, session_id);
        return;
    };
    commitTerminal(shard, allocator, session, session_id, .owned(response, 0), keep_alive);
}

// Select the local error body by the routed client protocol: OpenAI-flavored
// for /chat/completions, Anthropic-envelope for /v1/messages, JSON-RPC for
// /mcp. Each adapter renders the protocol-neutral `FailureKind` into its own
// wire format.
pub fn errorBody(client_protocol: messages.ClientProtocol, kind: forwarding_errors.FailureKind, allocator: std.mem.Allocator, keep_alive: bool) ![]u8 {
    return switch (client_protocol) {
        .openai_chat => chat.renderError(kind, allocator, keep_alive),
        .anthropic_messages => messages_api.renderError(kind, allocator, keep_alive),
        .mcp_jsonrpc => mcp.renderError(kind, allocator, keep_alive),
    };
}

// Client-protocol-aware 401 body in each route's own error envelope. Both
// call sites that render a rejected JWT use this. Every ClientProtocol arm is
// explicit (no `else` catch-all), so a future protocol must choose its own
// 401 body.
pub fn unauthorized(client_protocol: messages.ClientProtocol, allocator: std.mem.Allocator, keep_alive: bool) ![]u8 {
    return switch (client_protocol) {
        .openai_chat => chat.renderUnauthorized(allocator, keep_alive),
        .anthropic_messages => messages_api.renderUnauthorized(allocator, keep_alive),
        .mcp_jsonrpc => mcp.renderUnauthorized(allocator, keep_alive),
    };
}

// Charge one output chunk against the per-connection and per-shard output
// budgets, then enqueue it. On the per-connection ceiling the chunk is freed
// and an error returned so the caller closes. On the aggregate ceiling the
// shard first evicts the session holding the most queued output until
// the enqueue fits; if that cannot make room, the chunk is freed and the
// caller closes.
//
// The eviction victim comes from the intrusive max-heap, never a
// full-session scan. The offender is upserted provisionally (current bytes
// plus the pending chunk) before eviction, so the heap stays exact through
// the loop; a rejected enqueue restores its entry to the bytes it still holds.
pub fn enqueueOutput(shard: *GatewayShard, allocator: std.mem.Allocator, session: *client_session.ClientSession, session_id: types.SessionId, chunk: client_session.OutputChunk) !void {
    var owned = chunk;
    const added = owned.outputBytes();
    if (session.output_bytes +| added > shard.limits.max_output_bytes_per_connection) {
        owned.deinit(allocator);
        return error.OutputBudgetExceeded;
    }
    shard.output_heap.upsert(session_id, session.output_bytes + added);
    // A session can never be its own eviction victim: when the offender's
    // provisional entry reaches the heap top it is set aside while other
    // holders are evicted, then re-inserted. It is recognized before the
    // stale-entry check because its provisional bytes deliberately differ
    // from what it holds until the enqueue succeeds. If eviction cannot make
    // room the offender is rejected below (same outcome as the old full scan).
    var offender_entry: ?output_heap.Entry = null;
    while (shard.output_bytes +| added > shard.limits.max_output_bytes_per_shard) {
        const victim_entry = shard.output_heap.popMax();
        const victim = victim_entry orelse break;
        if (victim.session_id == session_id) {
            offender_entry = victim;
            continue;
        }
        // Defensive: never trust a stale heap entry. Eager updates make this
        // rare; a dropped entry just means the offender is rejected below.
        const victim_session = shard.sessions.getPtr(victim.session_id) orelse continue;
        if (victim_session.output_bytes != victim.output_bytes) continue;
        closeSession(shard, allocator, victim.session_id);
    }
    if (offender_entry) |offender| {
        shard.output_heap.upsert(offender.session_id, offender.output_bytes);
    }
    if (shard.output_bytes +| added > shard.limits.max_output_bytes_per_shard) {
        shard.output_heap.upsert(session_id, session.output_bytes);
        owned.deinit(allocator);
        return error.OutputBudgetExceeded;
    }
    session.enqueueOwned(allocator, owned) catch |err| {
        shard.output_heap.upsert(session_id, session.output_bytes);
        return err;
    };
    shard.output_bytes += added;
}

// Mark the session as having output to write and ensure it is queued for
// the end-of-batch eager drain. `markWriting` starts or preserves the
// write-progress deadline; EPOLLOUT is deliberately not armed here. If the
// pending-write list is startup-preallocated to the session ceiling.
pub fn queueOutputFlush(shard: *GatewayShard, _: std.mem.Allocator, session: *client_session.ClientSession, session_id: types.SessionId) void {
    if (session.state != .writing) session.markWriting(sys.monotonicNs());
    if (session.pending_write) return;
    session.pending_write = true;
    std.debug.assert(shard.pending_writes.items.len < shard.pending_writes.capacity);
    shard.pending_writes.appendAssumeCapacity(session_id);
}

// Redis-style eager write drain. Runs once per event batch, before the next
// epoll wait. Connections whose output was queued during the batch are
// written immediately; only sockets whose kernel buffer rejects the write
// get EPOLLOUT armed. A terminal keep-alive drain can redispatch a retained
// pipelined request that immediately produces more output, so the ingress
// and drain buffers are swapped until nothing new is produced.
//
// The per-turn write budget bounds records and bytes written per
// turn; the crossing session's write is included and the remaining sessions
// are swapped back into the ingress buffer for the next turn.
pub fn flushPendingOutputs(shard: *GatewayShard, allocator: std.mem.Allocator) void {
    while (shard.pending_writes.items.len > 0 or shard.pending_writes_next.items.len > 0) {
        // Move the ingress batch into the drain buffer. Appends made by
        // draining (pipelined redispatch) always land in `pending_writes`,
        // which after this swap is a different allocation than the buffer
        // `ids` points at, so iteration never aliases a live append target.
        std.mem.swap(std.ArrayListUnmanaged(types.SessionId), &shard.pending_writes, &shard.pending_writes_next);
        const ids = shard.pending_writes_next.items;
        shard.pending_writes_next.items.len = 0;
        var crossed = false;
        var examined: usize = 0;
        for (ids) |session_id| {
            if (shard.turn.write_records >= shard.limits.turn_budget.write_records or
                shard.turn.write_bytes >= shard.limits.turn_budget.write_bytes)
            {
                crossed = true;
                break;
            }
            examined += 1;
            const session = shard.sessions.getPtr(session_id) orelse continue;
            session.pending_write = false;
            if (session.state != .writing) continue;
            read_path.flushClientOutput(shard, allocator, session_id, session);
        }
        if (crossed) {
            // Swap the unprocessed remainder back into the ingress buffer; the
            // next turn continues flushing it.
            for (ids[examined..]) |session_id| {
                std.debug.assert(shard.pending_writes.items.len < shard.pending_writes.capacity);
                shard.pending_writes.appendAssumeCapacity(session_id);
            }
            break;
        }
    }
}

pub fn closeSession(shard: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId) void {
    if (shard.sessions.fetchRemove(session_id)) |entry| {
        shard.session_removals += 1;
        var session = entry.value;
        shard.output_bytes -|= session.output_bytes;
        shard.output_heap.remove(session_id);
        removeFromSessionDirectory(shard, &session);
        releaseReadCapacity(shard, &session);
        if (session.token) |token| {
            if (messages.isInlineRequestId(token.request_id)) {
                // Fused inline request: every stage is owned by this thread.
                // Remove it from the bounded local pending list or cancel the
                // active transfer directly; there is no cross-thread state.
                if (!admission.removePendingUpstream(shard, allocator, token.request_id)) {
                    if (shard.transport) |*transport| _ = transport.cancel(token.request_id);
                }
            } else {
                switch (shard.preparation_pool.cancelFromShard(shard.id, token)) {
                    .shard_owned => {
                        // The tombstone was published; clean up shard-local
                        // stages. A prepared-lane start is discarded on drain.
                        if (!admission.removePendingUpstream(shard, allocator, token.request_id)) {
                            if (shard.transport) |*transport| {
                                switch (transport.cancel(token.request_id)) {
                                    .destroyed => _ = shard.preparation_pool.terminalizeBeforeTransport(token, .cancellation, .already_consumed),
                                    .deferred => _ = shard.preparation_pool.terminalizeBeforeTransport(token, .cancellation, .transport_owned),
                                    .not_found => {},
                                }
                            }
                        }
                    },
                    .worker_owned, .wrong_shard, .stale => {},
                }
            }
        }
        shard.epoll.del(session.fd);
        sys.close(session.fd);
        metrics.finalizeCloseMetrics(shard, allocator, &session);
        session.deinit(allocator);
    }
}

// One-second maintenance scan. It closes sessions whose write or read has
// stalled and trims idle keep-alive buffer capacity. IDs are collected first
// and closed after iteration so the session map is never mutated while
// its iterator is live. The scan walks the shard's session directory with a
// persistent cursor and processes at most `turn_budget.maintenance_sessions`
// sessions per turn, so a full sweep is round-robin and no turn pays
// a full-table scan.
pub fn idleScan(shard: *GatewayShard, allocator: std.mem.Allocator, now_ns: u64) void {
    shard.stalled_sessions.clearRetainingCapacity();
    const budget = shard.limits.turn_budget.maintenance_sessions;
    const count = shard.session_directory.items.len;
    var cursor = shard.idle_scan_cursor;
    var processed: usize = 0;
    while (processed < budget and count > 0) : (processed += 1) {
        if (cursor >= count) cursor = 0;
        const session_id = shard.session_directory.items[cursor];
        cursor += 1;
        const session = shard.sessions.getPtr(session_id) orelse continue;
        if (session.writeStalled(now_ns, shard_mod.write_idle_timeout_ns)) {
            shard.stalled_sessions.append(allocator, session_id) catch {
                closeSession(shard, allocator, session_id);
                return;
            };
            continue;
        }
        if (session.state != .reading) continue;
        // Read-idle close applies only to keep-alive sessions waiting for
        // the next request. Queued streams are excluded: they await upstream
        // events by design and must not be killed for client silence. A
        // session holding a partial frame (non-empty read buffer) uses the
        // read progress timeout instead of the keep-alive idle timeout
        //; progress is measured by bytes read only.
        const read_timeout_ns = if (session.read_buf.items.len > 0)
            shard.limits.read_progress_timeout_ns
        else
            shard.limits.read_idle_timeout_ns;
        if (read_timeout_ns > 0 and
            session.last_read_ns != 0 and
            now_ns -| session.last_read_ns >= read_timeout_ns)
        {
            shard.stalled_sessions.append(allocator, session_id) catch {
                closeSession(shard, allocator, session_id);
                return;
            };
            continue;
        }
        // Idle keep-alive sessions release empty-but-large retained
        // buffers. Only fully consumed buffers are trimmed, so no in-flight
        // frame or pipelined suffix is ever discarded.
        if (session.read_buf.items.len == 0 and session.read_buf.capacity > shard_mod.read_buf_trim_capacity and
            now_ns -| session.last_read_ns >= shard_mod.idle_trim_interval_ns)
        {
            const released = session.read_buf.capacity;
            session.read_buf.shrinkAndFree(allocator, 0);
            shard.read_capacity_bytes -|= released;
            shard.preparation_pool.instrument.reportReadCapacity(shard.read_capacity_bytes);
        }
        if (session.output.items.len == 0 and session.output.capacity > shard_mod.output_trim_chunks and
            now_ns -| session.last_read_ns >= shard_mod.idle_trim_interval_ns)
        {
            session.output.shrinkAndFree(allocator, 0);
        }
    }
    shard.idle_scan_cursor = if (count == 0) 0 else cursor % count;
    for (shard.stalled_sessions.items) |session_id| closeSession(shard, allocator, session_id);
}

// Rehash the session table and the output heap's position map once their
// tombstones reach the `tombstones.rehashIfDue` budget. Monotonic session ids
// never reuse old slots, so without this a long-running shard degrades every
// lookup miss to a full-table probe. Allocation-free, but it moves entries:
// the shard loop calls it between passes, where no session pointer is live.
pub fn rehashFragmentedTables(shard: *GatewayShard) void {
    _ = tombstones.rehashIfDue(&shard.sessions, &shard.session_removals);
    shard.output_heap.rehashIfFragmented();
}

// Remove a session from the maintenance-scan directory, repairing the
// displaced entry's index after swapRemove.
fn removeFromSessionDirectory(shard: *GatewayShard, session: *client_session.ClientSession) void {
    const index = session.directory_index;
    const last = shard.session_directory.pop() orelse return;
    if (index != shard.session_directory.items.len) {
        shard.session_directory.items[index] = last;
        if (shard.sessions.getPtr(last)) |moved| moved.directory_index = index;
    }
}

// Release a session's retained read-buffer capacity from the shard meter.
fn releaseReadCapacity(shard: *GatewayShard, session: *client_session.ClientSession) void {
    if (session.read_buf.capacity > 0) {
        shard.read_capacity_bytes -|= session.read_buf.capacity;
        shard.preparation_pool.instrument.reportReadCapacity(shard.read_capacity_bytes);
    }
}

pub fn releaseStreamCredit(shard: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, session: *client_session.ClientSession, released: client_session.ReleasedCredit) bool {
    if (released.bytes == 0) return true;
    const token = session.token orelse {
        closeSession(shard, allocator, session_id);
        return false;
    };
    // The transfer lives on this shard's transport, so credit is a direct
    // same-thread call; no cross-thread routing is needed.
    const transport = if (shard.transport) |*value| value else {
        closeSession(shard, allocator, session_id);
        return false;
    };
    transport.addCredit(token.request_id, released.bytes, released.chunks);
    return true;
}

// Read the downstream status from a locally encoded response such as the
// preparation 400/404. Returns 0 when the bytes are not a framed HTTP response.
pub fn responseStatus(bytes: []const u8) u16 {
    if (!std.mem.startsWith(u8, bytes, "HTTP/")) return 0;
    const after_space = std.mem.indexOfScalar(u8, bytes, ' ') orelse return 0;
    const status_start = after_space + 1;
    if (bytes.len - status_start < 3) return 0;
    return std.fmt.parseUnsigned(u16, bytes[status_start .. status_start + 3], 10) catch 0;
}
