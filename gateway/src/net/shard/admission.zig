const std = @import("std");
const sys = @import("kosmoy-gateway-platform").linux;
const types = @import("kosmoy-gateway-platform");
const client_session = @import("../client_session.zig");
const scheduler = @import("kosmoy-gateway-scheduler");
const queues = @import("kosmoy-gateway-scheduler");
const messages = @import("kosmoy-gateway-upstream").messages;
const transport_mod = @import("kosmoy-gateway-upstream");
const records = @import("kosmoy-gateway-telemetry");
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const write_path = @import("write_path.zig");
const metrics = @import("metrics.zig");
const shard_mod = @import("../shard.zig");
const GatewayShard = shard_mod.GatewayShard;

// Admission of prepared requests into the shard-local transport and its bounded
// pending list. All functions operate on `*GatewayShard` and run on the owning
// shard thread; they never cross a thread boundary.

// Per-shard token bucket for the optional admission rate. Disabled
// (rate 0) grants every request with no state. The bucket holds one second of
// tokens as burst and refills on whole elapsed seconds.
pub const TokenBucket = struct {
    tokens: u64 = 0,
    last_refill_ns: u64 = 0,
    rate_per_second: u32 = 0,

    pub fn take(self: *TokenBucket, now_ns: u64, rate_per_second: u32) bool {
        if (rate_per_second == 0) return true;
        if (self.rate_per_second != rate_per_second or self.last_refill_ns == 0) {
            self.rate_per_second = rate_per_second;
            self.last_refill_ns = now_ns;
            self.tokens = rate_per_second;
        } else {
            const elapsed_ns = now_ns -| self.last_refill_ns;
            const elapsed_seconds = elapsed_ns / std.time.ns_per_s;
            const refill = elapsed_seconds * rate_per_second;
            if (refill > 0) {
                self.tokens = @min(rate_per_second, self.tokens + refill);
                self.last_refill_ns += elapsed_seconds * std.time.ns_per_s;
            }
        }
        if (self.tokens == 0) return false;
        self.tokens -= 1;
        return true;
    }
};

// Admission capacity on this shard: transport slots free, or bounded local
// pending space to hold a prepared request until a slot frees. This is the
// total-capacity predicate used by the event loop; per-compiled-target and
// token-rate admission are applied per request in `isolationAllows`.
pub fn canStartUpstreamTransfer(shard: *const GatewayShard) bool {
    const transport = if (shard.transport) |*value| value else return false;
    return transport.activeCount() < transport_mod.Limits.max_active_transfers or
        (shard.pending_local.items.len < scheduler.max_pending_admissions and shard.pending_local_bytes < scheduler.max_pending_admission_bytes);
}

// Per-request isolation admission: the compiled upstream target must be
// below its active cap and (when enabled) the shard token bucket must grant a
// token. A refusal keeps the request in the bounded pending list.
fn isolationAllows(shard: *GatewayShard, target_key: messages.ProviderCacheId) bool {
    const transport = if (shard.transport) |*value| value else return false;
    if (transport.targetActiveCount(target_key) >= shard.limits.isolation_active_cap) {
        shard.preparation_pool.instrument.count("isolation_cap_events");
        return false;
    }
    return shard.token_bucket.take(sys.monotonicNs(), shard.limits.isolation_token_rate_per_second);
}

// Retry shard-local pending admission after drainFinished freed slots.
// Bounded per turn; when the transport stays saturated the loop blocks in
// curl_multi_poll instead of spinning. Returns true when at least one pending
// request was admitted (used by the event loop's sleep decision).
pub fn retryPendingUpstream(shard: *GatewayShard, allocator: std.mem.Allocator) bool {
    const transport = if (shard.transport) |*value| value else return false;
    var index: usize = 0;
    var attempts: usize = 0;
    var admitted_any = false;
    while (index < shard.pending_local.items.len and attempts < shard.limits.turn_budget.local_retry) : (attempts += 1) {
        const prepared_start = shard.pending_local.items[index];
        const bytes = prepared_start.prepared.ownedPayloadBytes();
        if (transport.activeCount() >= transport_mod.Limits.max_active_transfers) break;
        // A request whose target is capped or which is rate-limited stays
        // pending; scan past it so cold-target work behind it still progresses.
        if (!isolationAllows(shard, prepared_start.prepared.operation.cacheKey())) {
            index += 1;
            continue;
        }
        transport.add(prepared_start.context, prepared_start.prepared) catch {
            shard.pending_local_bytes -|= bytes;
            _ = shard.pending_local.swapRemove(index);
            write_path.failBeforeHead(shard, allocator, prepared_start.context.session_id, prepared_start.context.keep_alive);
            _ = shard.preparation_pool.terminalizeBeforeTransport(prepared_start.context.token, .transport_setup_rejection, .already_consumed);
            continue;
        };
        shard.pending_local_bytes -|= bytes;
        _ = shard.pending_local.swapRemove(index);
        admitted_any = true;
    }
    return admitted_any;
}

// Drain preparation-worker results into the transport (or the bounded local
// pending list). Cancelled requests are discarded. Stops when neither
// transport capacity nor pending space remains so a full prepared lane backs
// up into preparation-worker pending admission. Returns true when the prepared
// lane made progress this turn.
pub fn drainPreparedRequests(shard: *GatewayShard, allocator: std.mem.Allocator) bool {
    var drained: usize = 0;
    while (drained < shard.limits.turn_budget.prepared_starts) : (drained += 1) {
        if (!canStartUpstreamTransfer(shard)) break;
        const prepared_start = shard.prepared_inbox.pop() orelse break;
        if (isPreparationCancelled(shard, prepared_start.context.token.request_id)) {
            _ = shard.preparation_pool.terminalizeBeforeTransport(prepared_start.context.token, .stale_prepared, .{ .prepared = prepared_start });
            continue;
        }
        tryStartUpstreamTransfer(shard, allocator, prepared_start);
    }
    // Draining this lane may unblock preparation workers holding bounded
    // pending admissions. Avoid scanning every worker when no slot was freed.
    if (drained > 0) shard.preparation_pool.notifyAdmissionRetry();
    return drained > 0;
}

pub fn isPreparationCancelled(shard: *GatewayShard, request_id: u64) bool {
    const stage = shard.preparation_pool.directoryStage(request_id) orelse return false;
    return stage == .cancelled;
}

// Admit one prepared start to the transport or the bounded local pending
// list. Transport add failure (allocation) fails that request. A request whose
// compiled target is at the isolation cap or which is rate-limited is queued.
pub fn tryStartUpstreamTransfer(shard: *GatewayShard, allocator: std.mem.Allocator, prepared_start: queues.PreparedStart) void {
    const transport = if (shard.transport) |*value| value else return;
    if (transport.activeCount() < transport_mod.Limits.max_active_transfers and
        isolationAllows(shard, prepared_start.prepared.operation.cacheKey()))
    {
        transport.add(prepared_start.context, prepared_start.prepared) catch {
            write_path.failBeforeHead(shard, allocator, prepared_start.context.session_id, prepared_start.context.keep_alive);
            _ = shard.preparation_pool.terminalizeBeforeTransport(prepared_start.context.token, .transport_setup_rejection, .already_consumed);
        };
        return;
    }
    shard.preparation_pool.instrument.count("saturation_events");
    queuePendingUpstream(shard, allocator, prepared_start.context.session_id, prepared_start.context.keep_alive, prepared_start.prepared.client_protocol, prepared_start);
}

// Hold one prepared request in the bounded shard-local pending list. On
// overflow the original 503 saturation response is committed and the
// request is disposed, matching the pre-fusion pending-admission contract.
pub fn queuePendingUpstream(shard: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, keep_alive: bool, client_protocol: messages.ClientProtocol, prepared_start: queues.PreparedStart) void {
    const bytes = prepared_start.prepared.ownedPayloadBytes();
    if (shard.pending_local.items.len >= scheduler.max_pending_admissions or bytes > scheduler.max_pending_admission_bytes -| shard.pending_local_bytes) {
        // terminalizeBeforeTransport owns and destroys the prepared record;
        // recordLocalFailure supplies the single synthetic saturation row.
        _ = shard.preparation_pool.terminalizeBeforeTransport(prepared_start.context.token, .admission_rejection, .{ .prepared = prepared_start });
        const session = shard.sessions.getPtr(session_id) orelse return;
        metrics.recordLocalFailure(shard, allocator, session, .saturated, 503);
        const unavailable = write_path.errorBody(client_protocol, .unavailable, allocator, keep_alive) catch {
            write_path.closeSession(shard, allocator, session_id);
            return;
        };
        write_path.commitTerminal(shard, allocator, session, session_id, .owned(unavailable, 0), keep_alive);
        return;
    }
    shard.pending_local.append(allocator, prepared_start) catch {
        _ = shard.preparation_pool.terminalizeBeforeTransport(prepared_start.context.token, .admission_rejection, .{ .prepared = prepared_start });
        write_path.closeSession(shard, allocator, session_id);
        return;
    };
    shard.pending_local_bytes += bytes;
    shard.preparation_pool.instrument.count("local_pending_usage");
}

// Remove and dispose a shard-local pending admission for a closing
// session. Returns true when the record was still held here.
pub fn removePendingUpstream(shard: *GatewayShard, allocator: std.mem.Allocator, request_id: u64) bool {
    _ = allocator;
    for (shard.pending_local.items, 0..) |prepared_start, index| {
        if (prepared_start.context.token.request_id != request_id) continue;
        shard.pending_local_bytes -|= prepared_start.prepared.ownedPayloadBytes();
        _ = shard.pending_local.swapRemove(index);
        _ = shard.preparation_pool.terminalizeBeforeTransport(prepared_start.context.token, .cancellation, .{ .prepared = prepared_start });
        return true;
    }
    return false;
}

// Release the request-directory entry for a preparation-path request at
// terminal event delivery. Inline requests have no entry; the remove is a
// no-op for their out-of-range ids.
pub fn releaseTerminalIdentity(shard: *GatewayShard, context: messages.RequestContext) void {
    _ = shard.preparation_pool.terminalizeBeforeTransport(context.token, .terminal_event, .none);
}

// Create and stamp the shard half of a telemetry record for an inline
// (fused) request. Best-effort: allocation failure returns null and the
// request proceeds unrecorded.
pub fn beginInlineMetrics(shard: *GatewayShard, gateway: virtual_gateway.Handle, body_len: usize, keep_alive: bool) ?*records.RequestMetrics {
    const request_id = shard.preparation_pool.freshRequestId() catch return null;
    const record = records.RequestMetrics.create(shard.allocator, request_id, gateway.gateway.id) catch return null;
    record.keep_alive = keep_alive;
    record.t_dequeue_ns = sys.monotonicNs();
    record.request_body_bytes = body_len;
    record.requested_at_ms = records.requestedAtMs();
    return record;
}

test "token bucket limits to the configured rate and refills" {
    var bucket: TokenBucket = .{};
    // Disabled (rate 0) grants every request.
    for (0..100) |_| try std.testing.expect(bucket.take(0, 0));

    const now: u64 = 1_000_000_000_000;
    try std.testing.expect(bucket.take(now, 4));
    try std.testing.expect(bucket.take(now, 4));
    try std.testing.expect(bucket.take(now, 4));
    try std.testing.expect(bucket.take(now, 4));
    // Burst of one second of tokens is consumed.
    try std.testing.expect(!bucket.take(now, 4));
    // One second later the bucket refills one second of tokens.
    try std.testing.expect(bucket.take(now + std.time.ns_per_s, 4));
    try std.testing.expect(bucket.take(now + std.time.ns_per_s, 4));
    try std.testing.expect(bucket.take(now + std.time.ns_per_s, 4));
    try std.testing.expect(bucket.take(now + std.time.ns_per_s, 4));
    try std.testing.expect(!bucket.take(now + std.time.ns_per_s, 4));
    // A rate change resets the bucket to a fresh burst.
    try std.testing.expect(bucket.take(now + std.time.ns_per_s, 1000));
}
