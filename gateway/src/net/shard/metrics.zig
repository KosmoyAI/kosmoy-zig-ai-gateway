const std = @import("std");
const sys = @import("kosmoy-gateway-platform").linux;
const client_session = @import("../client_session.zig");
const records = @import("kosmoy-gateway-telemetry");
const shard_mod = @import("../shard.zig");
const GatewayShard = shard_mod.GatewayShard;

// Per-request telemetry stamping and terminal submission on the owning shard
// thread. Best-effort everywhere: a failure here never affects request
// success/failure, matching the telemetry invariants.

pub fn gatewayIdSlice(stamps: *const client_session.MetricsStamps) []const u8 {
    return stamps.gateway_id[0..stamps.gateway_id_len];
}

pub fn credentialIdSlice(stamps: *const client_session.MetricsStamps) []const u8 {
    return stamps.credential_id[0..stamps.credential_id_len];
}

// Hold a worker-completed telemetry record on the session until the
// terminal output drains, merging the shard half of the stamps.
pub fn acceptMetrics(session: *client_session.ClientSession, metrics: ?*records.RequestMetrics) void {
    const record = metrics orelse return;
    // A session owns at most one record for its active request.  This guard is
    // defensive for duplicate terminal delivery: the first record remains
    // authoritative and a late duplicate is destroyed at the ownership gate.
    if (session.pending_metrics != null) {
        record.destroy();
        return;
    }
    const stamps = &session.metrics_stamps;
    if (stamps.active) {
        record.mergeShardStamps(stamps.t_frame_ns, stamps.t_submit_ns, stamps.t_head_ns, 0, stamps.requested_at_ms);
    }
    record.setCredentialId(credentialIdSlice(stamps));
    session.pending_metrics = record;
}

// Finalize and submit the pending record once all terminal output drained.
pub fn finalizeMetrics(shard: *GatewayShard, session: *client_session.ClientSession) void {
    if (session.pending_metrics) |record| {
        record.t_drained_ns = sys.monotonicNs();
        shard.metrics_engine.?.submit(shard.metrics_lane, record);
        session.pending_metrics = null;
    }
    session.metrics_stamps.active = false;
    session.metrics_stamps.stream_usage_present = false;
}

// Record a gateway-local failure (saturation, HTTP/1.0 rejection) with the
// shard stamps already captured for this request. Submitted immediately;
// the session may not drain normally.
pub fn recordLocalFailure(shard: *GatewayShard, allocator: std.mem.Allocator, session: *client_session.ClientSession, outcome: records.Outcome, status: u16) void {
    const stamps = &session.metrics_stamps;
    const request_id = shard.preparation_pool.freshRequestId() catch return;
    const record = records.RequestMetrics.create(allocator, request_id, gatewayIdSlice(stamps)) catch return;
    record.setCredentialId(credentialIdSlice(stamps));
    record.outcome = outcome;
    record.downstream_status = status;
    record.keep_alive = session.keep_alive;
    record.t_frame_ns = stamps.t_frame_ns;
    record.t_submit_ns = sys.monotonicNs();
    record.requested_at_ms = stamps.requested_at_ms;
    record.request_body_bytes = stamps.request_body_bytes;
    record.t_drained_ns = sys.monotonicNs();
    shard.metrics_engine.?.submit(shard.metrics_lane, record);
    stamps.active = false;
}

// Finalize a record on close: submit whatever is pending, or synthesize a
// disconnected record for a forwarded request that died before its terminal
// completion (whose worker record was freed by the cancelled transfer).
pub fn finalizeCloseMetrics(shard: *GatewayShard, allocator: std.mem.Allocator, session: *client_session.ClientSession) void {
    const stamps = &session.metrics_stamps;
    const now = sys.monotonicNs();
    if (session.pending_metrics) |record| {
        record.t_drained_ns = now;
        shard.metrics_engine.?.submit(shard.metrics_lane, record);
        session.pending_metrics = null;
    } else if (stamps.active) {
        // A forwarded request keeps the token's request id; a request that died
        // before submission gets a fresh one so synthetic records never collide.
        const request_id = if (session.token) |token| token.request_id else shard.preparation_pool.freshRequestId() catch return;
        const record = records.RequestMetrics.create(allocator, request_id, gatewayIdSlice(stamps)) catch return;
        record.setCredentialId(credentialIdSlice(stamps));
        record.outcome = .disconnected;
        record.keep_alive = session.keep_alive;
        record.t_frame_ns = stamps.t_frame_ns;
        record.t_submit_ns = stamps.t_submit_ns;
        record.t_head_ns = stamps.t_head_ns;
        record.requested_at_ms = stamps.requested_at_ms;
        record.request_body_bytes = stamps.request_body_bytes;
        record.t_drained_ns = now;
        shard.metrics_engine.?.submit(shard.metrics_lane, record);
    }
    stamps.active = false;
    stamps.stream_usage_present = false;
}

test "acceptMetrics keeps the first record and destroys duplicates" {
    const allocator = std.testing.allocator;
    const first = try records.RequestMetrics.create(allocator, 1, "gateway");
    const duplicate = try records.RequestMetrics.create(allocator, 2, "gateway");
    var session: client_session.ClientSession = .{ .fd = -1 };
    defer session.deinit(allocator);

    acceptMetrics(&session, first);
    acceptMetrics(&session, duplicate);
    try std.testing.expect(session.pending_metrics == first);
}

test "acceptMetrics without active stamps still transfers and stamps credential" {
    const allocator = std.testing.allocator;
    const record = try records.RequestMetrics.create(allocator, 3, "gateway");
    var session: client_session.ClientSession = .{ .fd = -1 };
    defer session.deinit(allocator);
    session.metrics_stamps.credential_id_len = 4;
    @memcpy(session.metrics_stamps.credential_id[0..4], "cred");

    acceptMetrics(&session, record);
    try std.testing.expect(session.pending_metrics == record);
    try std.testing.expectEqualStrings("cred", record.credentialId());
}
