const std = @import("std");
const builtin = @import("builtin");
const curl = @import("../curl.zig");
const messages = @import("../messages.zig");
const records = @import("kosmoy-gateway-telemetry");
const http = @import("kosmoy-gateway-http");
const catalog = @import("kosmoy-gateway-catalog");
const c = curl.c;
const curl_config = @import("curl_config.zig");
const callbacks = @import("callbacks.zig");
const transfer_mod = @import("transfer.zig");
const UpstreamTransfer = transfer_mod.UpstreamTransfer;
const pool = @import("transfer_pool.zig");
const debug_memory = @import("kosmoy-gateway-debug");

pub const max_active_transfers = 512;
pub const max_buffered_response_bytes_per_shard = 256 * 1024 * 1024;
pub const max_idle_transfers = max_active_transfers;
// Bounded retained MCP sidecars per shard. A lazy slot-owned
// sidecar (~21 KiB) is acquired on first MCP use and returned to this pool on
// recycle; an over-cap return frees the sidecar, so a gateway that serves few
// or no MCP requests retains at most 64 sidecars per shard (~1.3 MiB) instead
// of embedding the buffers in all 512 idle slots (~10 MiB). Active MCP
// transfers hold at most one sidecar each (<= 512).
pub const max_idle_mcp_sidecars = 64;
// Upper bound on distinct compiled upstream targets (`ProviderCacheId`) one
// shard transport can charge. Bounds the isolation map at startup;
// the catalog cap (4096 providers + 4096 MCP servers) fits inside it.
pub const max_distinct_targets = 8192;
// Default absolute upstream deadline in milliseconds. Config range is
// enforced by the env parser (`config.zig`); the transport accepts any u32 so
// tests can pin tiny deadlines. `CURLOPT_TIMEOUT_MS` is set before add and
// cleared on recycle.
pub const default_upstream_deadline_ms = 120_000;
pub const min_upstream_deadline_ms = 1_000;
pub const max_upstream_deadline_ms = 900_000;
pub const CancelResult = enum { not_found, deferred, destroyed };

// Test-only lifecycle observer installed before a shard starts. Atomic counts
// let the server's pre-global-cleanup hook prove that transport, CURLM and easy
// ownership all reached zero without dereferencing shard-owned objects.
pub const LifecycleProbe = struct {
    transports_created: std.atomic.Value(usize) = .init(0),
    easy_handles_created: std.atomic.Value(usize) = .init(0),
    live_transports: std.atomic.Value(usize) = .init(0),
    live_multis: std.atomic.Value(usize) = .init(0),
    live_easy_handles: std.atomic.Value(usize) = .init(0),
};

pub const UpstreamTransferPoolStats = struct {
    initialized: usize = 0,
    reused: usize = 0,
    destroyed: usize = 0,
    invariant_configurations: usize = 0,
    header_lists_built: usize = 0,
    header_lists_reused: usize = 0,
    header_lists_freed: usize = 0,
};

pub const EventSink = struct {
    context: *anyopaque,
    // `metrics` carries the best-effort telemetry record on terminal events
    // (buffered, end, failure) and is null for head/data delivery.
    // Delivery is synchronous and callback-safe. The sink consumes the event
    // before returning. It may reentrantly request cancellation, but the
    // transport defers slot/index mutation until the callback stack is gone.
    emitFn: *const fn (*anyopaque, messages.RequestContext, messages.EventData, ?*records.RequestMetrics) anyerror!void,

    pub fn emit(self: EventSink, context: messages.RequestContext, data: messages.EventData, metrics: ?*records.RequestMetrics) !void {
        try self.emitFn(self.context, context, data, metrics);
    }
};

// UpstreamTransport is the shard-local libcurl multi orchestrator: it owns the
// CURLM, tracks active transfers by request id, drives the nonblocking loop,
// and applies streaming credit/backpressure. The transfer-slot lifecycle and
// request configuration live in `transfer.zig` / `transfer_pool.zig`; the curl
// callbacks and low-level option helpers in `callbacks.zig` / `curl_config.zig`.
// One transport per shard, driven only by its shard thread.
pub const UpstreamTransport = struct {
    allocator: std.mem.Allocator,
    multi: *c.CURLM,
    sink: EventSink,
    active: std.ArrayList(*UpstreamTransfer) = .empty,
    requests: std.AutoHashMapUnmanaged(u64, *UpstreamTransfer) = .empty,
    idle_transfers: std.ArrayList(*UpstreamTransfer) = .empty,
    // Bounded idle pool of lazy MCP sidecars. Sidecars are
    // returned here on slot recycle and destroyed on deinit or when the pool is
    // over `max_idle_mcp_sidecars`.
    idle_mcp_sidecars: std.ArrayList(*transfer_mod.McpSidecar) = .empty,
    max_idle_mcp_sidecars: usize = max_idle_mcp_sidecars,
    // Per-compiled-target active transfer counts for the isolation cap. One
    // entry per distinct `ProviderCacheId` seen on this shard.
    target_active: std.AutoHashMapUnmanaged(messages.ProviderCacheId, usize) = .empty,
    transfer_pool_stats: UpstreamTransferPoolStats = .{},
    buffered_response_bytes: usize = 0,
    buffered_response_limit: usize = max_buffered_response_bytes_per_shard,
    sink_callback_depth: usize = 0,
    lifecycle_probe: ?*LifecycleProbe = null,
    // Absolute upstream deadline in milliseconds, applied per request via
    // `CURLOPT_TIMEOUT_MS`.
    upstream_deadline_ms: u32 = default_upstream_deadline_ms,

    pub fn bufferedResponsePressure(self: *const UpstreamTransport) bool {
        return self.buffered_response_bytes >= self.buffered_response_limit * 9 / 10;
    }

    pub fn init(allocator: std.mem.Allocator, sink: EventSink) !UpstreamTransport {
        return initWithBufferedLimit(allocator, sink, max_buffered_response_bytes_per_shard);
    }

    pub fn initWithBufferedLimit(allocator: std.mem.Allocator, sink: EventSink, buffered_response_limit: usize) !UpstreamTransport {
        return initWithLimits(allocator, sink, buffered_response_limit, default_upstream_deadline_ms);
    }

    pub fn initWithLimits(allocator: std.mem.Allocator, sink: EventSink, buffered_response_limit: usize, upstream_deadline_ms: u32) !UpstreamTransport {
        const multi = c.curl_multi_init() orelse return error.CurlMultiInitFailed;
        errdefer _ = c.curl_multi_cleanup(multi);
        try curl_config.multiCheck(c.curl_multi_setopt(multi, c.CURLMOPT_MAX_TOTAL_CONNECTIONS, @as(c_long, max_active_transfers)));
        // Without an explicit bound, libcurl 8.14 sizes the idle cache at four
        // times the transfers running at that instant. When a shard's in-flight
        // count dips, it closes warm provider connections and reopens them on
        // the next request. Under load that exhausts ephemeral ports and shows
        // up as local 502s. The total-connection cap above still applies.
        try curl_config.multiCheck(c.curl_multi_setopt(multi, c.CURLMOPT_MAXCONNECTS, @as(c_long, max_active_transfers)));
        var transport = UpstreamTransport{ .allocator = allocator, .multi = multi, .sink = sink, .buffered_response_limit = buffered_response_limit, .upstream_deadline_ms = upstream_deadline_ms };
        // Fixed-max containers preallocated at startup: allocation
        // failure prevents startup, never a mid-request enqueue.
        errdefer {
            transport.active.deinit(allocator);
            transport.requests.deinit(allocator);
            transport.idle_transfers.deinit(allocator);
            transport.idle_mcp_sidecars.deinit(allocator);
            transport.target_active.deinit(allocator);
        }
        try transport.active.ensureTotalCapacity(allocator, max_active_transfers);
        try transport.requests.ensureTotalCapacity(allocator, max_active_transfers);
        try transport.idle_transfers.ensureTotalCapacity(allocator, max_idle_transfers);
        try transport.idle_mcp_sidecars.ensureTotalCapacity(allocator, max_idle_mcp_sidecars);
        try transport.target_active.ensureTotalCapacity(allocator, max_distinct_targets);
        return transport;
    }

    pub fn deinit(self: *UpstreamTransport) void {
        // Active handles must leave CURLM before their borrowed request pointers
        // are cleared. Only then may idle slots, their slists and finally the
        // multi connection cache be destroyed.
        while (self.active.pop()) |transfer| {
            _ = self.requests.remove(transfer.context.?.token.request_id);
            _ = c.curl_multi_remove_handle(self.multi, transfer.easy);
            self.releaseTarget(transfer);
            self.recycleTransfer(transfer);
        }
        self.active.deinit(self.allocator);
        self.requests.deinit(self.allocator);
        for (self.idle_transfers.items) |transfer| self.destroySlot(transfer);
        self.idle_transfers.deinit(self.allocator);
        for (self.idle_mcp_sidecars.items) |sidecar| self.allocator.destroy(sidecar);
        self.idle_mcp_sidecars.deinit(self.allocator);
        self.target_active.deinit(self.allocator);
        _ = c.curl_multi_cleanup(self.multi);
        if (self.lifecycle_probe) |probe| {
            _ = probe.live_multis.fetchSub(1, .acq_rel);
            _ = probe.live_transports.fetchSub(1, .acq_rel);
        }
    }

    pub fn attachLifecycleProbeForTesting(self: *UpstreamTransport, probe: *LifecycleProbe) void {
        std.debug.assert(self.lifecycle_probe == null);
        std.debug.assert(self.active.items.len == 0 and self.idle_transfers.items.len == 0);
        self.lifecycle_probe = probe;
        _ = probe.transports_created.fetchAdd(1, .monotonic);
        _ = probe.live_transports.fetchAdd(1, .release);
        _ = probe.live_multis.fetchAdd(1, .release);
    }

    pub fn primeIdleTransferForTesting(self: *UpstreamTransport) !void {
        const transfer = try self.acquireTransfer();
        self.recycleTransfer(transfer);
    }

    pub fn activeCount(self: *const UpstreamTransport) usize {
        return self.active.items.len;
    }

    pub fn requestCount(self: *const UpstreamTransport) usize {
        return self.requests.count();
    }

    // Active transfers charged to one compiled upstream target.
    pub fn targetActiveCount(self: *const UpstreamTransport, target_key: messages.ProviderCacheId) usize {
        return self.target_active.get(target_key) orelse 0;
    }

    // Diagnostic walk over per-target active counts for the isolation decision
    // benchmarks. Context is an opaque visitor token, never a shard pointer.
    pub fn visitTargetCounts(self: *const UpstreamTransport, context: *anyopaque, visitFn: *const fn (*anyopaque, messages.ProviderCacheId, usize) void) void {
        var iterator = self.target_active.iterator();
        while (iterator.next()) |entry| visitFn(context, entry.key_ptr.*, entry.value_ptr.*);
    }

    // Charge one transfer to its compiled target. The map is preallocated to
    // `max_distinct_targets`, so this only allocates in un-preallocated tests.
    fn retainTarget(self: *UpstreamTransport, transfer: *UpstreamTransfer) !void {
        const result = try self.target_active.getOrPut(self.allocator, transfer.target_key);
        if (result.found_existing) {
            result.value_ptr.* += 1;
        } else {
            result.value_ptr.* = 1;
        }
    }

    // Release one transfer's per-target charge. Idempotent for detached slots.
    pub fn releaseTarget(self: *UpstreamTransport, transfer: *UpstreamTransfer) void {
        const entry = self.target_active.getPtr(transfer.target_key) orelse return;
        if (entry.* > 1) {
            entry.* -= 1;
        } else {
            _ = self.target_active.remove(transfer.target_key);
        }
    }

    pub fn visitRequestIds(self: *const UpstreamTransport, context: *anyopaque, visitFn: *const fn (*anyopaque, u64) void) void {
        var iterator = self.requests.keyIterator();
        while (iterator.next()) |request_id| visitFn(context, request_id.*);
    }

    pub fn idleTransferCount(self: *const UpstreamTransport) usize {
        return self.idle_transfers.items.len;
    }

    pub fn transferPoolStats(self: *const UpstreamTransport) UpstreamTransferPoolStats {
        return self.transfer_pool_stats;
    }

    pub fn add(self: *UpstreamTransport, context: messages.RequestContext, prepared: messages.PreparedRequest) !void {
        var owns_prepared = true;
        defer if (owns_prepared) prepared.deinit(self.allocator);
        if (self.active.items.len >= max_active_transfers) return error.TransportSaturated;

        const transfer = try self.acquireTransfer();
        transfer.begin(context, prepared, self.active.items.len);
        owns_prepared = false;
        errdefer self.recycleTransfer(transfer);

        try transfer.configureRequest(&self.transfer_pool_stats);
        try self.active.append(self.allocator, transfer);
        errdefer _ = self.active.pop();
        try self.requests.put(self.allocator, context.token.request_id, transfer);
        errdefer _ = self.requests.remove(context.token.request_id);
        try curl_config.multiCheck(c.curl_multi_add_handle(self.multi, transfer.easy));
        // Charge the transfer to its compiled target AFTER every fallible step
        // so a rolled-back add never leaks an isolation count.
        try self.retainTarget(transfer);
    }

    pub fn addCredit(self: *UpstreamTransport, request_id: u64, bytes: usize, chunks: usize) void {
        const transfer = self.findRequest(request_id) orelse return;
        transfer.credit = @min(messages.initial_credit, transfer.credit +| bytes);
        transfer.inflight_chunks -|= chunks;
        if (transfer.paused and transfer.credit > 0 and transfer.inflight_chunks < messages.max_inflight_chunks) {
            transfer.paused = false;
            curl_config.easyCheck(c.curl_easy_pause(transfer.easy, c.CURLPAUSE_CONT)) catch {
                transfer.callback_error = error.UpstreamResumeFailed;
            };
        }
    }

    pub fn cancel(self: *UpstreamTransport, request_id: u64) CancelResult {
        const transfer = self.requests.get(request_id) orelse return .not_found;
        if (self.sink_callback_depth != 0) {
            transfer.cancel_requested = true;
            return .deferred;
        }
        if (!transfer.detached) {
            _ = self.removeActive(transfer.active_index);
            _ = c.curl_multi_remove_handle(self.multi, transfer.easy);
            transfer.detached = true;
        }
        self.destroyTransfer(transfer);
        return .destroyed;
    }

    pub fn perform(self: *UpstreamTransport) !void {
        for (self.active.items) |transfer| {
            if (transfer.paused and transfer.credit > 0 and transfer.inflight_chunks < messages.max_inflight_chunks) {
                transfer.paused = false;
                curl_config.easyCheck(c.curl_easy_pause(transfer.easy, c.CURLPAUSE_CONT)) catch {
                    transfer.callback_error = error.UpstreamResumeFailed;
                };
            }
        }
        var running: c_int = 0;
        try curl_config.multiCheck(c.curl_multi_perform(self.multi, &running));
    }

    pub fn poll(self: *UpstreamTransport, event_fd: std.posix.fd_t, timeout_ms: c_int) !bool {
        var extra = c.curl_waitfd{
            .fd = event_fd,
            .events = c.CURL_WAIT_POLLIN,
            .revents = 0,
        };
        var ready: c_int = 0;
        try curl_config.multiCheck(c.curl_multi_poll(self.multi, &extra, 1, timeout_ms, &ready));
        return (extra.revents & c.CURL_WAIT_POLLIN) != 0;
    }

    pub fn drainFinished(self: *UpstreamTransport) void {
        var remaining: c_int = 0;
        while (c.curl_multi_info_read(self.multi, &remaining)) |message| {
            if (message.*.msg != c.CURLMSG_DONE) continue;
            const easy = message.*.easy_handle orelse continue;
            var private: ?*anyopaque = null;
            curl_config.easyCheck(c.curl_easy_getinfo(easy, c.CURLINFO_PRIVATE, &private)) catch continue;
            // CURLOPT_PRIVATE points at the slot for the whole slot lifetime (set
            // once in configureInvariant); completion consumes the association
            // before recycle, so CURLM messages never require an active-array scan.
            const transfer: *UpstreamTransfer = @ptrCast(@alignCast(private orelse continue));
            _ = self.removeActive(transfer.active_index);
            _ = c.curl_multi_remove_handle(self.multi, easy);
            transfer.detached = true;
            if (!transfer.cancel_requested) transfer.finish(message.*.data.result);
            _ = self.requests.remove(transfer.context.?.token.request_id);
            self.recycleTransfer(transfer);
        }
        // Sink callbacks run from curl_multi_perform and from finish() above.
        // Only now are both stacks gone and CURLMSG_DONE associations consumed.
        self.applyDeferredCancellations();
    }

    fn applyDeferredCancellations(self: *UpstreamTransport) void {
        std.debug.assert(self.sink_callback_depth == 0);
        var index = self.active.items.len;
        while (index > 0) {
            index -= 1;
            const transfer = self.active.items[index];
            if (!transfer.cancel_requested) continue;
            _ = self.removeActive(index);
            _ = c.curl_multi_remove_handle(self.multi, transfer.easy);
            transfer.detached = true;
            self.destroyTransfer(transfer);
        }
    }

    // --- Slot-pool wrappers ------------------------------------------------
    //
    // The pool implementation lives in `transfer_pool.zig` and operates on
    // `*UpstreamTransport` on this same thread.

    fn findRequest(self: *UpstreamTransport, request_id: u64) ?*UpstreamTransfer {
        return pool.findRequest(self, request_id);
    }

    fn destroyTransfer(self: *UpstreamTransport, transfer: *UpstreamTransfer) void {
        pool.destroyTransfer(self, transfer);
    }

    fn removeActive(self: *UpstreamTransport, index: usize) *UpstreamTransfer {
        return pool.removeActive(self, index);
    }

    fn acquireTransfer(self: *UpstreamTransport) !*UpstreamTransfer {
        return pool.acquireTransfer(self);
    }

    fn recycleTransfer(self: *UpstreamTransport, transfer: *UpstreamTransfer) void {
        pool.recycleTransfer(self, transfer);
    }

    fn destroySlot(self: *UpstreamTransport, transfer: *UpstreamTransfer) void {
        pool.destroySlot(self, transfer);
    }
};

pub const TestHooks = if (builtin.is_test) struct {
    pub fn stageDetached(engine: *UpstreamTransport, context: messages.RequestContext, prepared: messages.PreparedRequest) !void {
        const transfer = try engine.acquireTransfer();
        transfer.begin(context, prepared, 0);
        errdefer engine.recycleTransfer(transfer);
        try engine.requests.put(engine.allocator, context.token.request_id, transfer);
        transfer.detached = true;
    }
} else struct {};

test "buffered callback enforces response cap and releases accumulated body" {
    const allocator = std.testing.allocator;
    const request_body = try allocator.dupe(u8, "{}");
    defer allocator.free(request_body);
    var transfer = UpstreamTransfer{
        .allocator = allocator,
        .context = .{ .token = .{ .request_id = 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false },
        .prepared = .{ .body = .fromAllocation(request_body), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://localhost/", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = false } } },
        .easy = undefined,
        .sink = undefined,
        .status = 200,
    };
    defer transfer.buffered_body.deinit(allocator);

    var bytes = [_]u8{ 'a', 'b' };
    try std.testing.expectEqual(@as(usize, bytes.len), callbacks.writeCallback(&bytes, 1, bytes.len, &transfer));
    try std.testing.expectEqualStrings("ab", transfer.buffered_body.items);

    transfer.total_bytes = messages.max_response_bytes - 1;
    try std.testing.expectEqual(@as(usize, 0), callbacks.writeCallback(&bytes, 1, bytes.len, &transfer));
    try std.testing.expect(transfer.callback_error.? == error.ResponseTooLarge);
    try std.testing.expectEqualStrings("ab", transfer.buffered_body.items);
}

test "buffered callback meters actual capacity with a tiny shard limit" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.initWithBufferedLimit(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit }, 4);
    defer engine.deinit();
    var remote_status: messages.ModelStatus = .{};
    remote_status.probe_reserved.store(true, .release);
    const slot = try engine.acquireTransfer();
    slot.begin(.{ .token = .{ .request_id = 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false }, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "", .status = &remote_status }, .cache_key = .{ .generation_id = 1 }, .streaming = false, .holds_probe = true } } }, 0);
    slot.status = 200;
    var first = [_]u8{ 'a', 'b', 'c', 'd' };
    try std.testing.expectEqual(@as(usize, 4), callbacks.writeCallback(&first, 1, first.len, slot));
    try std.testing.expectEqual(@as(usize, 4), engine.buffered_response_bytes);
    var extra = [_]u8{'e'};
    try std.testing.expectEqual(@as(usize, 0), callbacks.writeCallback(&extra, 1, 1, slot));
    try std.testing.expect(slot.callback_error.? == error.BufferedResponseBudgetExceeded);
    slot.finish(c.CURLE_WRITE_ERROR);
    try std.testing.expect(remote_status.reachable.load(.acquire));
    try std.testing.expect(remote_status.has_quota.load(.acquire));
    try std.testing.expect(!remote_status.probe_reserved.load(.acquire));
    engine.recycleTransfer(slot);
    try std.testing.expectEqual(@as(usize, 0), engine.buffered_response_bytes);
}

test "only definitive buffered quota errors exhaust remote quota" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, event: messages.EventData, _: ?*records.RequestMetrics) !void {
            messages.deinitEvent(event, std.testing.allocator);
        }
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const bodies = [_][]const u8{
        "{\"error\":{\"type\":\"rate_limit_error\",\"code\":\"rate_limit_exceeded\"}}",
        "{\"error\":{\"message\":\"billing exhausted\",\"type\":\"invalid_request_error\",\"code\":\"insufficient_quota\"}}",
    };
    var statuses = [_]messages.ModelStatus{ .{}, .{} };
    for (bodies, 0..) |body, index| {
        const slot = try engine.acquireTransfer();
        slot.begin(.{ .token = .{ .request_id = index + 1, .preparer_id = 0 }, .shard_id = 0, .session_id = index + 1, .keep_alive = false }, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "", .status = &statuses[index] }, .cache_key = .{ .generation_id = 1 }, .streaming = false } } }, 0);
        slot.status = 429;
        slot.content_type = .application_json;
        slot.headers_complete = true;
        try std.testing.expectEqual(body.len, callbacks.writeCallback(@constCast(body.ptr), 1, body.len, slot));
        slot.finish(c.CURLE_OK);
        engine.recycleTransfer(slot);
    }
    try std.testing.expect(statuses[0].has_quota.load(.acquire));
    try std.testing.expect(!statuses[1].has_quota.load(.acquire));
    statuses[1].completeHttp(200, false, 10, 1);
    try std.testing.expect(statuses[1].has_quota.load(.acquire));
}

test "streaming requests classify definitive buffered quota errors" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, event: messages.EventData, _: ?*records.RequestMetrics) !void {
            messages.deinitEvent(event, std.testing.allocator);
        }
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const bodies = [_][]const u8{
        // Generic rate-limit 429 stays quota-neutral.
        "{\"error\":{\"type\":\"rate_limit_error\",\"code\":\"rate_limit_exceeded\"}}",
        // Definitive OpenAI insufficient_quota envelope exhausts the remote.
        "{\"error\":{\"message\":\"billing exhausted\",\"type\":\"invalid_request_error\",\"code\":\"insufficient_quota\"}}",
    };
    var statuses = [_]messages.ModelStatus{ .{}, .{} };
    for (bodies, 0..) |body, index| {
        const slot = try engine.acquireTransfer();
        slot.begin(.{ .token = .{ .request_id = index + 1, .preparer_id = 0 }, .shard_id = 0, .session_id = index + 1, .keep_alive = false }, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "", .status = &statuses[index] }, .cache_key = .{ .generation_id = 1 }, .streaming = true } } }, 0);
        slot.status = 429;
        slot.content_type = .application_json;
        slot.headers_complete = true;
        try std.testing.expectEqual(body.len, callbacks.writeCallback(@constCast(body.ptr), 1, body.len, slot));
        slot.finish(c.CURLE_OK);
        engine.recycleTransfer(slot);
    }
    try std.testing.expect(statuses[0].has_quota.load(.acquire));
    try std.testing.expect(!statuses[1].has_quota.load(.acquire));
}

test "event delivery callback failure is remote-status neutral" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, event: messages.EventData, _: ?*records.RequestMetrics) !void {
            if (event == .data) return error.InjectedDeliveryFailure;
        }
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    var remote_status: messages.ModelStatus = .{};
    remote_status.probe_reserved.store(true, .release);
    const slot = try engine.acquireTransfer();
    slot.begin(.{ .token = .{ .request_id = 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false }, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "", .status = &remote_status }, .cache_key = .{ .generation_id = 1 }, .streaming = true, .holds_probe = true } } }, 0);
    slot.status = 200;
    slot.headers_complete = true;
    var byte = [_]u8{'x'};
    try std.testing.expectEqual(@as(usize, 0), callbacks.writeCallback(&byte, 1, byte.len, slot));
    try std.testing.expect(slot.callback_error.? == error.EventDeliveryFailed);
    slot.finish(c.CURLE_WRITE_ERROR);
    try std.testing.expect(remote_status.reachable.load(.acquire));
    try std.testing.expect(remote_status.has_quota.load(.acquire));
    try std.testing.expect(!remote_status.probe_reserved.load(.acquire));
    engine.recycleTransfer(slot);
}

test "stream usage is captured before downstream cancellation" {
    const Sink = struct {
        transfer: ?*UpstreamTransfer = null,
        fn emit(context: *anyopaque, _: messages.RequestContext, event: messages.EventData, _: ?*records.RequestMetrics) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (event == .data) {
                std.testing.allocator.free(event.data);
                self.transfer.?.cancel_requested = true;
            }
        }
    };
    var sink: Sink = .{};
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink, .emitFn = Sink.emit });
    defer engine.deinit();
    const slot = try engine.acquireTransfer();
    sink.transfer = slot;
    slot.begin(.{ .token = .{ .request_id = 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false }, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = true } } }, 0);
    slot.status = 200;
    slot.headers_complete = true;
    const body = "data: {\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}\n\n";
    try std.testing.expectEqual(@as(usize, 0), callbacks.writeCallback(@constCast(body.ptr), 1, body.len, slot));
    try std.testing.expect(slot.usage_sse.usage.present);
    try std.testing.expectEqual(@as(u64, 7), slot.usage_sse.usage.prompt_tokens);
    engine.recycleTransfer(slot);
}

test "transport engine reuses complete transfer slots and cleans the pool" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };

    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    var deinitialized = false;
    defer if (!deinitialized) engine.deinit();

    const first = try engine.acquireTransfer();
    engine.recycleTransfer(first);
    try std.testing.expectEqual(@as(usize, 1), engine.idleTransferCount());

    const second = try engine.acquireTransfer();
    try std.testing.expect(first == second);
    try std.testing.expectEqual(@as(usize, 1), engine.transferPoolStats().initialized);
    try std.testing.expectEqual(@as(usize, 1), engine.transferPoolStats().reused);
    try std.testing.expectEqual(@as(usize, 1), engine.transferPoolStats().invariant_configurations);
    engine.recycleTransfer(second);

    engine.deinit();
    deinitialized = true;
    try std.testing.expectEqual(@as(usize, 1), engine.transferPoolStats().destroyed);
}

test "transfer slot isolates provider headers and clears borrowed request state" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };

    const slot = try engine.acquireTransfer();
    slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "one")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/one", .auth_header_line = "authorization: Bearer account-one", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = false } } }, 0);
    try slot.configureRequest(&engine.transfer_pool_stats);
    try std.testing.expectEqualStrings("authorization: Bearer account-one", std.mem.span(slot.headers.?.next.*.data));
    engine.recycleTransfer(slot);

    // PRIVATE is invariant userdata pointing at this slot; it is set once in
    // configureInvariant and persists across recycle (never freed while the easy
    // handle lives, because destroySlot cleans up the handle before the slot).
    var private: ?*anyopaque = undefined;
    try curl_config.easyCheck(c.curl_easy_getinfo(slot.easy, c.CURLINFO_PRIVATE, &private));
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(slot)), private);
    try std.testing.expect(slot.context == null and slot.prepared == null);

    const reused = try engine.acquireTransfer();
    try std.testing.expect(reused == slot);
    reused.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "two")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/two", .auth_header_line = "api-key: account-two", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 2 }, .streaming = false } } }, 0);
    try reused.configureRequest(&engine.transfer_pool_stats);
    try std.testing.expectEqualStrings("api-key: account-two", std.mem.span(reused.headers.?.next.*.data));
    try std.testing.expectEqual(@as(usize, 2), engine.transferPoolStats().header_lists_built);
    try std.testing.expectEqual(@as(usize, 1), engine.transferPoolStats().header_lists_freed);
    engine.recycleTransfer(reused);

    const same_provider = try engine.acquireTransfer();
    same_provider.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "three")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/three", .auth_header_line = "api-key: account-two", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 2 }, .streaming = false } } }, 0);
    try same_provider.configureRequest(&engine.transfer_pool_stats);
    try std.testing.expectEqual(@as(usize, 1), engine.transferPoolStats().header_lists_reused);
    engine.recycleTransfer(same_provider);

    // Reusing an ordinal in a later catalog generation must rebuild copied
    // credentials even if allocator address reuse made provider pointers equal.
    const later_generation = try engine.acquireTransfer();
    later_generation.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "four")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/four", .auth_header_line = "api-key: rotated-account-two", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 3, .provider_ordinal = 0 }, .streaming = false } } }, 0);
    try later_generation.configureRequest(&engine.transfer_pool_stats);
    try std.testing.expectEqualStrings("api-key: rotated-account-two", std.mem.span(later_generation.headers.?.next.*.data));
    try std.testing.expectEqual(@as(usize, 3), engine.transferPoolStats().header_lists_built);
    try std.testing.expectEqual(@as(usize, 2), engine.transferPoolStats().header_lists_freed);
    engine.recycleTransfer(later_generation);
}

test "transfer begin stamps the context upstream protocol" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };

    const slot = try engine.acquireTransfer();
    slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "one")), .client_protocol = .anthropic_messages, .upstream_protocol = .anthropic_messages, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/one", .auth_header_line = "x-api-key: account-one", .extra_header_line = "anthropic-version: 2023-06-01", .upstream_protocol = .anthropic_messages, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = false } } }, 0);
    try std.testing.expectEqual(@as(messages.UpstreamProtocol, .anthropic_messages), slot.context.?.upstream_protocol);
    engine.recycleTransfer(slot);
}

test "transfer slot builds an anthropic header list with x-api-key and anthropic-version" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };

    const anthropic = try engine.acquireTransfer();
    anthropic.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "one")), .client_protocol = .anthropic_messages, .upstream_protocol = .anthropic_messages, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/one", .auth_header_line = "x-api-key: account-anthropic", .extra_header_line = "anthropic-version: 2023-06-01", .upstream_protocol = .anthropic_messages, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = false } } }, 0);
    try anthropic.configureRequest(&engine.transfer_pool_stats);
    const anthropic_lines = callbacks.slistLines(anthropic.headers);
    try std.testing.expectEqual(@as(usize, 4), anthropic_lines.count);
    try std.testing.expectEqualStrings("content-type: application/json", anthropic_lines.lines[0]);
    try std.testing.expectEqualStrings("x-api-key: account-anthropic", anthropic_lines.lines[1]);
    try std.testing.expectEqualStrings("anthropic-version: 2023-06-01", anthropic_lines.lines[2]);
    try std.testing.expectEqualStrings("expect:", anthropic_lines.lines[3]);
    try std.testing.expectEqual(@as(usize, 1), engine.transferPoolStats().header_lists_built);
    engine.recycleTransfer(anthropic);

    // Same provider key reuses the four-line list.
    const same_provider = try engine.acquireTransfer();
    same_provider.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "two")), .client_protocol = .anthropic_messages, .upstream_protocol = .anthropic_messages, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/two", .auth_header_line = "x-api-key: account-anthropic", .extra_header_line = "anthropic-version: 2023-06-01", .upstream_protocol = .anthropic_messages, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = false } } }, 0);
    try same_provider.configureRequest(&engine.transfer_pool_stats);
    try std.testing.expectEqual(@as(usize, 1), engine.transferPoolStats().header_lists_reused);
    engine.recycleTransfer(same_provider);

    // A subsequent non-anthropic account (no extra line) frees the four-line
    // list and rebuilds the shorter three-line one.
    const openai = try engine.acquireTransfer();
    openai.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "three")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/three", .auth_header_line = "authorization: Bearer account-three", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 2 }, .streaming = false } } }, 0);
    try openai.configureRequest(&engine.transfer_pool_stats);
    const openai_lines = callbacks.slistLines(openai.headers);
    try std.testing.expectEqual(@as(usize, 3), openai_lines.count);
    try std.testing.expectEqualStrings("content-type: application/json", openai_lines.lines[0]);
    try std.testing.expectEqualStrings("authorization: Bearer account-three", openai_lines.lines[1]);
    try std.testing.expectEqualStrings("expect:", openai_lines.lines[2]);
    try std.testing.expectEqual(@as(usize, 2), engine.transferPoolStats().header_lists_built);
    try std.testing.expectEqual(@as(usize, 1), engine.transferPoolStats().header_lists_freed);
    engine.recycleTransfer(openai);
}

test "configured cancellation and response limit recycle one transfer slot" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 7, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    try engine.add(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "cancel")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/held", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 7 }, .streaming = false } } });
    _ = engine.cancel(context.token.request_id);
    try std.testing.expectEqual(@as(usize, 0), engine.activeCount());
    try std.testing.expectEqual(@as(usize, 1), engine.idleTransferCount());

    const slot = try engine.acquireTransfer();
    slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "limit")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/limit", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 7 }, .streaming = false } } }, 0);
    try slot.configureRequest(&engine.transfer_pool_stats);
    slot.status = 200;
    slot.total_bytes = messages.max_response_bytes;
    var byte: [1]u8 = .{'x'};
    try std.testing.expectEqual(@as(usize, 0), callbacks.writeCallback(&byte, 1, 1, slot));
    try std.testing.expect(slot.callback_error.? == error.ResponseTooLarge);
    engine.recycleTransfer(slot);
    try std.testing.expectEqual(@as(usize, 1), engine.idleTransferCount());
    try std.testing.expectEqual(@as(usize, 1), engine.transferPoolStats().reused);
}

test "partial request configuration returns a known clean transfer slot" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 9, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    const slot = try engine.acquireTransfer();
    slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "failure")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/failure", .auth_header_line = "authorization: failure-test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{}, .streaming = false } } }, 0);
    try std.testing.expectError(error.InvalidHeaderCacheKey, slot.configureRequest(&engine.transfer_pool_stats));
    engine.recycleTransfer(slot);

    try std.testing.expect(slot.context == null and slot.prepared == null);
    // Request-varying options are cleared on recycle, but the callback userdata
    // (PRIVATE etc.) is invariant: it points at this slot, which is set once in
    // configureInvariant and never cleared, so a recycled slot keeps it.
    var private: ?*anyopaque = undefined;
    try curl_config.easyCheck(c.curl_easy_getinfo(slot.easy, c.CURLINFO_PRIVATE, &private));
    try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(slot)), private);
    try std.testing.expectEqual(@as(usize, 1), engine.idleTransferCount());
}

test "completion and cancellation removal repair first middle and last active indexes" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    var transfers: [3]UpstreamTransfer = undefined;

    for ([_]usize{ 0, 1, 2 }) |removed_index| {
        engine.active.clearRetainingCapacity();
        for (&transfers, 0..) |*transfer, index| {
            transfer.active_index = index;
            try engine.active.append(std.testing.allocator, transfer);
        }
        const removed = engine.removeActive(removed_index);
        try std.testing.expect(removed == &transfers[removed_index]);
        for (engine.active.items, 0..) |transfer, index| try std.testing.expectEqual(index, transfer.active_index);
    }
    engine.active.clearRetainingCapacity();
}

test "reentrant sink cancellation defers current and sibling slot recycle" {
    const Sink = struct {
        engine: ?*UpstreamTransport = null,
        current_id: u64,
        sibling_id: u64,
        observed_indexed: bool = false,

        fn emit(context: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const engine = self.engine.?;
            try std.testing.expectEqual(CancelResult.deferred, engine.cancel(self.current_id));
            try std.testing.expectEqual(CancelResult.deferred, engine.cancel(self.sibling_id));
            self.observed_indexed = engine.requestCount() == 2 and engine.activeCount() == 2 and engine.idleTransferCount() == 0;
        }
    };
    var sink: Sink = .{ .current_id = 77, .sibling_id = 78 };
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink, .emitFn = Sink.emit });
    defer engine.deinit();
    sink.engine = &engine;
    for ([_]u64{ sink.current_id, sink.sibling_id }, 0..) |request_id_value, index| {
        const transfer = try engine.acquireTransfer();
        transfer.begin(.{ .token = .{ .request_id = request_id_value, .preparer_id = 0 }, .shard_id = 0, .session_id = request_id_value, .keep_alive = false }, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "body")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = true } } }, index);
        try engine.active.append(std.testing.allocator, transfer);
        try engine.requests.put(std.testing.allocator, request_id_value, transfer);
    }

    const current = engine.requests.get(sink.current_id).?;
    try current.emitEvent(.end, null);
    try std.testing.expect(sink.observed_indexed);
    try std.testing.expectEqual(@as(usize, 2), engine.requestCount());
    engine.applyDeferredCancellations();
    try std.testing.expectEqual(@as(usize, 0), engine.requestCount());
    try std.testing.expectEqual(@as(usize, 0), engine.activeCount());
    try std.testing.expectEqual(@as(usize, 2), engine.idleTransferCount());
}

fn effectiveMethod(easy: *c.CURL) ![]const u8 {
    var ptr: [*c]u8 = null;
    try curl_config.easyCheck(c.curl_easy_getinfo(easy, c.CURLINFO_EFFECTIVE_METHOD, &ptr));
    return std.mem.span(ptr);
}

test "transfer deadline is applied per request and recycle clears it" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.initWithLimits(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit }, max_buffered_response_bytes_per_shard, 3000);
    defer engine.deinit();
    try std.testing.expectEqual(@as(u32, 3000), engine.upstream_deadline_ms);
    var defaults = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer defaults.deinit();
    try std.testing.expectEqual(@as(u32, default_upstream_deadline_ms), defaults.upstream_deadline_ms);
    const context = messages.RequestContext{ .token = .{ .request_id = 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };

    // Configuring a request with the deadline set must succeed, and the slot
    // must recycle cleanly: `clearRequestOptions` resets `CURLOPT_TIMEOUT_MS`
    // to 0 so a reused slot never carries the previous deadline. A failed
    // clear would destroy the slot instead of pooling it.
    const slot = try engine.acquireTransfer();
    slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/deadline", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = false } } }, 0);
    try slot.configureRequest(&engine.transfer_pool_stats);
    engine.recycleTransfer(slot);
    try std.testing.expectEqual(@as(usize, 1), engine.idleTransferCount());
    try std.testing.expect(slot.context == null and slot.prepared == null);
}

test "curl timeout completion emits a timeout failure reason" {
    const Sink = struct {
        events: [2]messages.EventData = undefined,
        count: usize = 0,
        fn emit(context: *anyopaque, _: messages.RequestContext, event: messages.EventData, _: ?*records.RequestMetrics) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.events[self.count] = event;
            self.count += 1;
        }
    };
    var sink: Sink = .{};
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink, .emitFn = Sink.emit });
    defer engine.deinit();
    var remote_status: messages.ModelStatus = .{};
    remote_status.probe_reserved.store(true, .release);
    const context = messages.RequestContext{ .token = .{ .request_id = 11, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    const slot = try engine.acquireTransfer();
    slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/held", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "", .status = &remote_status }, .cache_key = .{ .generation_id = 1 }, .streaming = true, .holds_probe = true } } }, 0);
    slot.status = 200;
    slot.headers_complete = true;
    // A timeout after the streaming head is a post-head failure: the reason
    // rides the event so the shard can distinguish drain-close from 502/504.
    slot.finish(c.CURLE_OPERATION_TIMEDOUT);
    try std.testing.expectEqual(@as(usize, 1), sink.count);
    try std.testing.expect(sink.events[0] == .failure);
    try std.testing.expectEqual(messages.FailureReason.timeout, sink.events[0].failure);
    // The provider answered with a head, so the gateway's own deadline is
    // remote-status neutral.
    try std.testing.expect(remote_status.reachable.load(.acquire));
    try std.testing.expect(!remote_status.probe_reserved.load(.acquire));
    engine.recycleTransfer(slot);
}

test "only transport failures before the response head mark a remote unreachable" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const Case = struct { code: c.CURLcode, head_received: bool, reachable_after: bool };
    const cases = [_]Case{
        .{ .code = c.CURLE_OPERATION_TIMEDOUT, .head_received = true, .reachable_after = true },
        .{ .code = c.CURLE_PARTIAL_FILE, .head_received = true, .reachable_after = true },
        .{ .code = c.CURLE_RECV_ERROR, .head_received = true, .reachable_after = true },
        .{ .code = c.CURLE_OPERATION_TIMEDOUT, .head_received = false, .reachable_after = false },
        .{ .code = c.CURLE_COULDNT_CONNECT, .head_received = false, .reachable_after = false },
        .{ .code = c.CURLE_RECV_ERROR, .head_received = false, .reachable_after = false },
    };
    for (cases, 0..) |case, index| {
        var remote_status: messages.ModelStatus = .{};
        const context = messages.RequestContext{ .token = .{ .request_id = index + 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
        const slot = try engine.acquireTransfer();
        slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "", .status = &remote_status }, .cache_key = .{ .generation_id = 1 }, .streaming = true } } }, 0);
        if (case.head_received) {
            slot.status = 200;
            slot.headers_complete = true;
        }
        slot.finish(case.code);
        try std.testing.expectEqual(case.reachable_after, remote_status.reachable.load(.acquire));
        engine.recycleTransfer(slot);
    }
}

test "a request releases only the probe reservation it owns" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, event: messages.EventData, _: ?*records.RequestMetrics) !void {
            messages.deinitEvent(event, std.testing.allocator);
        }
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const Outcome = enum { http, transport_failure, neutral, disposed };
    var request_id: u64 = 0;
    for ([_]Outcome{ .http, .transport_failure, .neutral, .disposed }) |outcome| {
        for ([_]bool{ false, true }) |owner| {
            // Some request holds the remote's probe; only that owner may
            // release it, whichever way its transfer ends.
            var remote_status: messages.ModelStatus = .{};
            remote_status.probe_reserved.store(true, .release);
            request_id += 1;
            const context = messages.RequestContext{ .token = .{ .request_id = request_id, .preparer_id = 0 }, .shard_id = 0, .session_id = request_id, .keep_alive = false };
            const slot = try engine.acquireTransfer();
            slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "", .status = &remote_status }, .cache_key = .{ .generation_id = 1 }, .streaming = false, .holds_probe = owner } } }, 0);
            switch (outcome) {
                .http => {
                    slot.status = 200;
                    slot.content_type = .application_json;
                    slot.headers_complete = true;
                    slot.finish(c.CURLE_OK);
                },
                .transport_failure => slot.finish(c.CURLE_COULDNT_CONNECT),
                .neutral => {
                    slot.callback_error = error.EventDeliveryFailed;
                    slot.finish(c.CURLE_WRITE_ERROR);
                },
                // Cancellation or a rolled-back add recycles without a status update.
                .disposed => {},
            }
            if (outcome == .disposed) {
                engine.recycleTransfer(slot);
                try std.testing.expectEqual(!owner, remote_status.probe_reserved.load(.acquire));
                continue;
            }
            try std.testing.expectEqual(!owner, remote_status.probe_reserved.load(.acquire));
            // A later request reserves the probe before this slot recycles:
            // an owner already settled by its status update never releases twice.
            remote_status.probe_reserved.store(true, .release);
            engine.recycleTransfer(slot);
            try std.testing.expect(remote_status.probe_reserved.load(.acquire));
        }
    }
}

// Minimal HTTP CONNECT proxy for one tunnel attempt: it reads the CONNECT
// request and answers per `script`. Every wait is bounded so a failing test
// reports instead of hanging in `join`.
const TestConnectProxy = struct {
    const linux = std.os.linux;
    const Script = enum {
        // 502 to the CONNECT: the tunnel is refused.
        refuse,
        // Tunnel established, then the origin never answers.
        silent_origin,
        // Tunnel established, then the origin answers 201 with `{}`.
        origin_created,
    };
    const timeout_ms = 5_000;

    thread: std.Thread,
    port: u16,

    fn start(script: Script) !TestConnectProxy {
        const fd: i32 = @intCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
        if (linux.errno(@intCast(fd)) != .SUCCESS) return error.ListenFailed;
        errdefer _ = linux.close(fd);
        var addr = linux.sockaddr.in{ .family = linux.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }), .zero = [_]u8{0} ** 8 };
        if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.ListenFailed;
        if (linux.errno(linux.listen(fd, 1)) != .SUCCESS) return error.ListenFailed;
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        if (linux.errno(linux.getsockname(fd, @ptrCast(&addr), &len)) != .SUCCESS) return error.ListenFailed;
        return .{ .thread = try std.Thread.spawn(.{}, serve, .{ fd, script }), .port = std.mem.bigToNative(u16, addr.port) };
    }

    fn join(self: *TestConnectProxy) void {
        self.thread.join();
    }

    fn serve(listen_fd: i32, script: Script) void {
        defer _ = linux.close(listen_fd);
        var listen_poll = [_]linux.pollfd{.{ .fd = listen_fd, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&listen_poll, 1, timeout_ms) != 1) return;
        const accept_rc = linux.accept4(listen_fd, null, null, linux.SOCK.CLOEXEC);
        if (linux.errno(accept_rc) != .SUCCESS) return;
        const fd: i32 = @intCast(accept_rc);
        defer _ = linux.close(fd);
        const read_timeout = linux.timeval{ .sec = timeout_ms / std.time.ms_per_s, .usec = 0 };
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&read_timeout).ptr, @sizeOf(linux.timeval));
        var buffer: [8 * 1024]u8 = undefined;
        const connect_request = readUntil(fd, &buffer, "\r\n\r\n") orelse return;
        if (!std.mem.startsWith(u8, connect_request, "CONNECT ")) return;
        switch (script) {
            .refuse => writeAll(fd, "HTTP/1.1 502 Bad Gateway\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"),
            .silent_origin => {
                writeAll(fd, "HTTP/1.1 200 Connection established\r\n\r\n");
                // Hold the tunnel until the client gives up and closes it.
                while (true) {
                    const rc = linux.read(fd, &buffer, buffer.len);
                    if (linux.errno(rc) == .INTR) continue;
                    if (linux.errno(rc) != .SUCCESS or rc == 0) return;
                }
            },
            .origin_created => {
                writeAll(fd, "HTTP/1.1 200 Connection established\r\n\r\n");
                // The tunneled request carries the two-byte body `{}`.
                _ = readUntil(fd, &buffer, "{}") orelse return;
                writeAll(fd, "HTTP/1.1 201 Created\r\ncontent-type: application/json\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}");
            },
        }
    }

    fn readUntil(fd: i32, buffer: []u8, marker: []const u8) ?[]const u8 {
        var length: usize = 0;
        while (std.mem.indexOf(u8, buffer[0..length], marker) == null) {
            if (length == buffer.len) return null;
            const rc = linux.read(fd, buffer[length..].ptr, buffer.len - length);
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc == 0) return null else {
                    length += rc;
                },
                .INTR => continue,
                else => return null,
            }
        }
        return buffer[0..length];
    }

    fn writeAll(fd: i32, bytes: []const u8) void {
        var written: usize = 0;
        while (written < bytes.len) {
            const rc = linux.write(fd, bytes[written..].ptr, bytes.len - written);
            switch (linux.errno(rc)) {
                .SUCCESS => written += rc,
                .INTR => continue,
                else => return,
            }
        }
    }
};

test "a proxy CONNECT response is never taken for the provider's response head" {
    const Sink = struct {
        failure: ?messages.FailureReason = null,
        buffered_status: u16 = 0,
        fn emit(context: *anyopaque, _: messages.RequestContext, event: messages.EventData, _: ?*records.RequestMetrics) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (event) {
                .failure => |reason| self.failure = reason,
                .buffered => |buffered| self.buffered_status = buffered.status,
                else => {},
            }
            messages.deinitEvent(event, std.testing.allocator);
        }
    };
    const Case = struct { script: TestConnectProxy.Script, failure: ?messages.FailureReason, buffered_status: u16, reachable_after: bool };
    const cases = [_]Case{
        // A refused tunnel and a silent origin are failures before the
        // provider's head: the remote is unreachable, even though the proxy
        // sent a complete status line and blank line.
        .{ .script = .refuse, .failure = .other, .buffered_status = 0, .reachable_after = false },
        .{ .script = .silent_origin, .failure = .timeout, .buffered_status = 0, .reachable_after = false },
        // Through an established tunnel the provider's own head is used.
        .{ .script = .origin_created, .failure = null, .buffered_status = 201, .reachable_after = true },
    };
    for (cases, 0..) |case, index| {
        var proxy = try TestConnectProxy.start(case.script);
        defer proxy.join();
        var sink: Sink = .{};
        var engine = try UpstreamTransport.initWithLimits(std.testing.allocator, .{ .context = &sink, .emitFn = Sink.emit }, max_buffered_response_bytes_per_shard, 1_000);
        defer engine.deinit();
        var remote_status: messages.ModelStatus = .{};
        var url_buffer: [64]u8 = undefined;
        const url = try std.fmt.bufPrintZ(&url_buffer, "http://127.0.0.1:{}/v1/chat/completions", .{proxy.port});
        var proxy_buffer: [64]u8 = undefined;
        const proxy_url = try std.fmt.bufPrintZ(&proxy_buffer, "http://127.0.0.1:{}", .{proxy.port});
        const request_id = index + 1;
        const context = messages.RequestContext{ .token = .{ .request_id = request_id, .preparer_id = 0 }, .shard_id = 0, .session_id = request_id, .keep_alive = false };
        try engine.add(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = url, .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "", .status = &remote_status }, .cache_key = .{ .generation_id = 1 }, .streaming = false } } });
        // What the proxy environment would configure, pinned to the fake
        // proxy: tunnel through CONNECT, with no `no_proxy` exception.
        const easy = engine.requests.get(request_id).?.easy;
        try curl_config.easyCheck(c.curl_easy_setopt(easy, c.CURLOPT_PROXY, proxy_url.ptr));
        try curl_config.easyCheck(c.curl_easy_setopt(easy, c.CURLOPT_NOPROXY, ""));
        try curl_config.easyCheck(c.curl_easy_setopt(easy, c.CURLOPT_HTTPPROXYTUNNEL, @as(c_long, 1)));
        var turns: usize = 0;
        while (engine.activeCount() > 0) : (turns += 1) {
            if (turns > 500) return error.TransferDidNotFinish;
            try engine.perform();
            engine.drainFinished();
            var ready: c_int = 0;
            try curl_config.multiCheck(c.curl_multi_poll(engine.multi, null, 0, 20, &ready));
        }
        try std.testing.expectEqual(case.failure, sink.failure);
        try std.testing.expectEqual(case.buffered_status, sink.buffered_status);
        try std.testing.expectEqual(case.reachable_after, remote_status.reachable.load(.acquire));
    }
}

test "per-target isolation counts track active transfers" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const target_a = messages.ProviderCacheId{ .generation_id = 1, .provider_ordinal = 0 };
    const target_b = messages.ProviderCacheId{ .generation_id = 1, .provider_ordinal = 1 };
    const context_a = messages.RequestContext{ .token = .{ .request_id = 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    const context_b = messages.RequestContext{ .token = .{ .request_id = 2, .preparer_id = 0 }, .shard_id = 0, .session_id = 2, .keep_alive = false };
    const context_a2 = messages.RequestContext{ .token = .{ .request_id = 3, .preparer_id = 0 }, .shard_id = 0, .session_id = 3, .keep_alive = false };

    try engine.add(context_a, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/a", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = target_a, .streaming = false } } });
    try engine.add(context_b, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/b", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = target_b, .streaming = false } } });
    try engine.add(context_a2, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/a2", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = target_a, .streaming = false } } });
    try std.testing.expectEqual(@as(usize, 2), engine.targetActiveCount(target_a));
    try std.testing.expectEqual(@as(usize, 1), engine.targetActiveCount(target_b));

    // Cancellation releases the per-target charge.
    _ = engine.cancel(1);
    try std.testing.expectEqual(@as(usize, 1), engine.targetActiveCount(target_a));
    _ = engine.cancel(2);
    try std.testing.expectEqual(@as(usize, 0), engine.targetActiveCount(target_b));
    _ = engine.cancel(3);
    try std.testing.expectEqual(@as(usize, 0), engine.targetActiveCount(target_a));
}

test "transport startup preallocation failure prevents startup cleanly" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const Sink = struct {
                fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
            };
            var sink_context: u8 = 0;
            var engine = try UpstreamTransport.init(allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
            defer engine.deinit();
        }
    }.run, .{});
}

// Test helper: build one owned storage buffer with the three MCP passthrough
// header values laid out contiguously, returning the storage plus the views a
// `PreparedMcpOperation` literal moves in (`header_storage` owns the buffer;
// `PreparedRequest.deinit` frees it once, never the individual views).
const TestMcpHeaders = struct {
    storage: []u8,
    accept: []const u8,
    content_type: []const u8,
    session_id: []const u8,

    fn build(allocator: std.mem.Allocator, accept: []const u8, content_type: []const u8, session_id: []const u8) !TestMcpHeaders {
        const total = accept.len + content_type.len + session_id.len;
        const storage = try allocator.alloc(u8, total);
        errdefer allocator.free(storage);
        var cursor: usize = 0;
        @memcpy(storage[cursor .. cursor + accept.len], accept);
        cursor += accept.len;
        @memcpy(storage[cursor .. cursor + content_type.len], content_type);
        cursor += content_type.len;
        @memcpy(storage[cursor .. cursor + session_id.len], session_id);
        return .{
            .storage = storage,
            .accept = storage[0..accept.len],
            .content_type = storage[accept.len .. accept.len + content_type.len],
            .session_id = storage[accept.len + content_type.len ..],
        };
    }
};

test "transfer slot configures get delete and post methods with slot isolation" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };

    // GET: POST=0, no body, CUSTOMREQUEST cleared (curl default GET).
    const get_slot = try engine.acquireTransfer();
    get_slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/get", .auth_header_line = "", .catalog_ordinal = 0, .mcp_server_name = "" }, .cache_key = .{ .generation_id = 1 }, .method = .get, .streaming = false } } }, 0);
    try get_slot.configureRequest(&engine.transfer_pool_stats);
    try std.testing.expectEqualStrings("GET", try effectiveMethod(get_slot.easy));
    engine.recycleTransfer(get_slot);

    // DELETE on the recycled slot: CUSTOMREQUEST must not leak from the GET.
    const delete_slot = try engine.acquireTransfer();
    try std.testing.expect(delete_slot == get_slot);
    delete_slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/delete", .auth_header_line = "", .catalog_ordinal = 0, .mcp_server_name = "" }, .cache_key = .{ .generation_id = 1 }, .method = .delete, .streaming = false } } }, 0);
    try delete_slot.configureRequest(&engine.transfer_pool_stats);
    try std.testing.expectEqualStrings("DELETE", try effectiveMethod(delete_slot.easy));
    engine.recycleTransfer(delete_slot);

    // POST on the recycled slot: CUSTOMREQUEST cleared again, and the body is
    // attached for the transfer. `CURLINFO_EFFECTIVE_METHOD` reports curl's
    // default GET until a transfer actually runs, so this assertion proves the
    // DELETE CUSTOMREQUEST from the previous request was cleared on recycle —
    // the real POST method on the wire is asserted by the shard loopback tests
    // (McpMockUpstream sees "POST /mcp HTTP/1.1").
    const post_slot = try engine.acquireTransfer();
    try std.testing.expect(post_slot == delete_slot);
    post_slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/post", .auth_header_line = "", .catalog_ordinal = 0, .mcp_server_name = "" }, .cache_key = .{ .generation_id = 1 }, .method = .post, .streaming = false } } }, 0);
    try post_slot.configureRequest(&engine.transfer_pool_stats);
    try std.testing.expectEqualStrings("GET", try effectiveMethod(post_slot.easy));
    engine.recycleTransfer(post_slot);
}

test "mcp header lists are rebuilt per request and never cache the session id" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 2, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    const header_cache_key = messages.ProviderCacheId{ .generation_id = 1, .provider_ordinal = 0 };

    const first = try engine.acquireTransfer();
    const first_headers = try TestMcpHeaders.build(std.testing.allocator, "application/json", "application/json", "client-session-1");
    first.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "authorization: Bearer mcp-key", .catalog_ordinal = 0, .mcp_server_name = "" }, .cache_key = header_cache_key, .method = .post, .header_storage = first_headers.storage, .accept = first_headers.accept, .content_type = first_headers.content_type, .session_id = first_headers.session_id, .streaming = false } } }, 0);
    try first.configureRequest(&engine.transfer_pool_stats);
    const first_lines = callbacks.slistLines(first.headers);
    try std.testing.expectEqual(@as(usize, 5), first_lines.count);
    try std.testing.expectEqualStrings("content-type: application/json", first_lines.lines[0]);
    try std.testing.expectEqualStrings("accept: application/json", first_lines.lines[1]);
    try std.testing.expectEqualStrings("authorization: Bearer mcp-key", first_lines.lines[2]);
    try std.testing.expectEqualStrings("mcp-session-id: client-session-1", first_lines.lines[3]);
    try std.testing.expectEqualStrings("expect:", first_lines.lines[4]);
    engine.recycleTransfer(first);

    // The same provider key with a different session id must rebuild the list:
    // the MCP path never consults the slot header cache.
    const second = try engine.acquireTransfer();
    const second_headers = try TestMcpHeaders.build(std.testing.allocator, "text/event-stream", "application/json", "client-session-2");
    second.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "authorization: Bearer mcp-key", .catalog_ordinal = 0, .mcp_server_name = "" }, .cache_key = header_cache_key, .method = .post, .header_storage = second_headers.storage, .accept = second_headers.accept, .content_type = second_headers.content_type, .session_id = second_headers.session_id, .streaming = false } } }, 0);
    try second.configureRequest(&engine.transfer_pool_stats);
    const second_lines = callbacks.slistLines(second.headers);
    try std.testing.expectEqual(@as(usize, 5), second_lines.count);
    try std.testing.expectEqualStrings("accept: text/event-stream", second_lines.lines[1]);
    try std.testing.expectEqualStrings("mcp-session-id: client-session-2", second_lines.lines[3]);
    // Rebuilt, never reused: two inline compositions into the slot-owned node
    // pool, zero cache reuses, and no heap slist was ever built or freed.
    try std.testing.expectEqual(@as(usize, 0), engine.transferPoolStats().header_lists_reused);
    try std.testing.expectEqual(@as(usize, 2), engine.transferPoolStats().header_lists_built);
    try std.testing.expectEqual(@as(usize, 0), engine.transferPoolStats().header_lists_freed);
    engine.recycleTransfer(second);
}

test "chat request after an mcp request rebuilds headers instead of reusing the mcp list" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 6, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    // The same (generation_id, provider_ordinal) both an MCP server and a
    // provider can hold: the common single-provider/single-MCP gateway
    // collides both ordinal spaces at 0.
    const shared_key = messages.ProviderCacheId{ .generation_id = 1, .provider_ordinal = 0 };

    // MCP request first: builds a passthrough list with the client's accept
    // and session id plus the MCP auth line.
    const mcp_slot = try engine.acquireTransfer();
    const mcp_headers = try TestMcpHeaders.build(std.testing.allocator, "text/event-stream", "application/json", "client-session-1");
    mcp_slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "authorization: Bearer mcp-key", .catalog_ordinal = 0, .mcp_server_name = "" }, .cache_key = shared_key, .method = .post, .header_storage = mcp_headers.storage, .accept = mcp_headers.accept, .content_type = mcp_headers.content_type, .session_id = mcp_headers.session_id, .streaming = false } } }, 0);
    try mcp_slot.configureRequest(&engine.transfer_pool_stats);
    const mcp_lines = callbacks.slistLines(mcp_slot.headers);
    try std.testing.expectEqual(@as(usize, 5), mcp_lines.count);
    engine.recycleTransfer(mcp_slot);

    // Chat request on the SAME recycled slot with the SAME cache key must NOT
    // reuse the MCP list: the chat list is rebuilt with its own content-type
    // and auth and none of the MCP passthrough headers leak upstream.
    const chat_slot = try engine.acquireTransfer();
    try std.testing.expect(chat_slot == mcp_slot);
    chat_slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/chat", .auth_header_line = "authorization: Bearer chat-key", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = shared_key, .streaming = false } } }, 0);
    try chat_slot.configureRequest(&engine.transfer_pool_stats);
    const chat_lines = callbacks.slistLines(chat_slot.headers);
    try std.testing.expectEqual(@as(usize, 3), chat_lines.count);
    try std.testing.expectEqualStrings("content-type: application/json", chat_lines.lines[0]);
    try std.testing.expectEqualStrings("authorization: Bearer chat-key", chat_lines.lines[1]);
    try std.testing.expectEqualStrings("expect:", chat_lines.lines[2]);
    for (chat_lines.lines[0..chat_lines.count]) |line| {
        // No MCP passthrough header may reach the chat upstream.
        try std.testing.expect(std.mem.indexOf(u8, line, "mcp-session-id") == null);
        try std.testing.expect(std.mem.indexOf(u8, line, "text/event-stream") == null);
        try std.testing.expect(std.mem.indexOf(u8, line, "mcp-key") == null);
    }
    // The inline MCP chain was replaced by a rebuilt heap chat list: zero
    // cache reuses, two lists built, and no heap slist was freed (the MCP
    // nodes are slot-owned, not freed).
    try std.testing.expectEqual(@as(usize, 0), engine.transferPoolStats().header_lists_reused);
    try std.testing.expectEqual(@as(usize, 2), engine.transferPoolStats().header_lists_built);
    try std.testing.expectEqual(@as(usize, 0), engine.transferPoolStats().header_lists_freed);
    engine.recycleTransfer(chat_slot);
}

test "mcp get with no headers builds a minimal bodyless header list" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 3, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };

    const slot = try engine.acquireTransfer();
    slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "", .catalog_ordinal = 0, .mcp_server_name = "" }, .cache_key = .{ .generation_id = 1 }, .method = .get, .streaming = false } } }, 0);
    try slot.configureRequest(&engine.transfer_pool_stats);
    const lines = callbacks.slistLines(slot.headers);
    // No client content-type on a bodyless GET: no content-type line, no auth
    // line, just the trailing expect.
    try std.testing.expectEqual(@as(usize, 1), lines.count);
    try std.testing.expectEqualStrings("expect:", lines.lines[0]);
    engine.recycleTransfer(slot);
}

test "header callback captures the upstream mcp session id and emitHead moves it" {
    const Sink = struct {
        events: [2]messages.EventData = undefined,
        count: usize = 0,

        fn emit(context: *anyopaque, _: messages.RequestContext, event: messages.EventData, _: ?*records.RequestMetrics) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.events[self.count] = event;
            self.count += 1;
        }
    };
    var sink: Sink = .{};
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 4, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    const slot = try engine.acquireTransfer();
    slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "", .catalog_ordinal = 0, .mcp_server_name = "mock-server" }, .cache_key = .{ .generation_id = 1 }, .method = .get, .streaming = true } } }, 0);
    // The lazy sidecar is acquired before any response header can arrive.
    try slot.ensureSidecar();
    slot.status = 200;
    slot.headers_complete = true;
    slot.content_type = .application_json;

    var first_line = "mcp-session-id: mock-session-1\r\n".*;
    try std.testing.expectEqual(@as(usize, first_line.len), callbacks.headerCallback(&first_line, 1, first_line.len, slot));
    try std.testing.expectEqualStrings("mock-session-1", slot.session_id_header.?);
    // The captured value is a borrow of the sidecar capture buffer.
    const captured = slot.session_id_header.?;
    const buffer_base = @intFromPtr(&slot.sidecar.?.session_id_buffer[0]);
    const buffer_end = buffer_base + slot.sidecar.?.session_id_buffer.len;
    const captured_ptr = @intFromPtr(captured.ptr);
    try std.testing.expect(captured_ptr >= buffer_base and captured_ptr + captured.len <= buffer_end);
    // A second occurrence overwrites the buffer (last wins), no allocation.
    var second_line = "Mcp-Session-Id: mock-session-2\r\n".*;
    _ = callbacks.headerCallback(&second_line, 1, second_line.len, slot);
    try std.testing.expectEqualStrings("mock-session-2", slot.session_id_header.?);

    try engine.active.append(std.testing.allocator, slot);
    try engine.requests.put(std.testing.allocator, context.token.request_id, slot);
    try slot.emitHead();
    try std.testing.expect(slot.session_id_header == null);
    try std.testing.expectEqual(@as(usize, 1), sink.count);
    try std.testing.expect(sink.events[0] == .response_head);
    const moved = sink.events[0].response_head.session_id orelse return error.MissingSessionId;
    try std.testing.expectEqualStrings("mock-session-2", moved);
    // The event borrows the slot capture buffer; deinitEvent drops it without
    // freeing (the borrow is valid until the slot is recycled). The transfer
    // is left active so engine.deinit recycles it and frees the prepared body.
    messages.deinitEvent(sink.events[0], std.testing.allocator);
}

test "releaseRequest drops an unconsumed mcp session id borrow" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 5, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    const slot = try engine.acquireTransfer();
    slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "", .catalog_ordinal = 0, .mcp_server_name = "mock-server" }, .cache_key = .{ .generation_id = 1 }, .method = .get, .streaming = true } } }, 0);
    try slot.ensureSidecar();
    var line = "mcp-session-id: mock-session-1\r\n".*;
    _ = callbacks.headerCallback(&line, 1, line.len, slot);
    try std.testing.expect(slot.session_id_header != null);
    // No terminal event was formed: recycling must drop the borrow (nothing is
    // freed — the capture lives in the sidecar buffer, which is returned to the
    // bounded idle pool and zeroed between requests).
    engine.recycleTransfer(slot);
    try std.testing.expect(slot.session_id_header == null);
    try std.testing.expect(slot.sidecar == null);
    // The returned sidecar is reset and retained in the engine's bounded pool.
    try std.testing.expectEqual(@as(usize, 1), engine.idle_mcp_sidecars.items.len);
}

test "mcp header composition reuses the slot-owned pool with zero heap allocations" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var tracking = debug_memory.Tracking.init(std.testing.allocator);
    const allocator = tracking.allocator();
    var engine = try UpstreamTransport.init(allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 9, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    const shared_key = messages.ProviderCacheId{ .generation_id = 1, .provider_ordinal = 0 };

    // First MCP request on a fresh slot: building the header list acquires the
    // lazy sidecar (the one-time ~21 KiB allocation on first MCP use) and must
    // perform no further heap allocation on the shard thread.
    const first = try engine.acquireTransfer();
    const first_headers = try TestMcpHeaders.build(allocator, "application/json", "application/json", "client-session-1");
    first.begin(context, .{ .body = .fromAllocation(try allocator.dupe(u8, "{}")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "authorization: Bearer mcp-key", .catalog_ordinal = 0, .mcp_server_name = "" }, .cache_key = shared_key, .method = .post, .header_storage = first_headers.storage, .accept = first_headers.accept, .content_type = first_headers.content_type, .session_id = first_headers.session_id, .streaming = false } } }, 0);
    try first.configureRequest(&engine.transfer_pool_stats);
    // The list is the sidecar's inline node pool, not a heap slist.
    try std.testing.expect(first.sidecar != null);
    try std.testing.expect(first.headers.? == &first.sidecar.?.header_nodes[0]);
    const first_lines = callbacks.slistLines(first.headers);
    try std.testing.expectEqual(@as(usize, 5), first_lines.count);
    engine.recycleTransfer(first);
    // The sidecar was returned to the bounded engine pool for reuse.
    try std.testing.expectEqual(@as(usize, 1), engine.idle_mcp_sidecars.items.len);

    // Second MCP request on the SAME recycled slot: the sidecar is re-acquired
    // from the engine pool and the scratch buffer is rewritten in place with
    // ZERO heap allocations (the steady-state MCP request path).
    const second = try engine.acquireTransfer();
    try std.testing.expect(second == first);
    const second_headers = try TestMcpHeaders.build(allocator, "text/event-stream", "application/json", "client-session-2");
    second.begin(context, .{ .body = .fromAllocation(try allocator.dupe(u8, "{}")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "authorization: Bearer mcp-key", .catalog_ordinal = 0, .mcp_server_name = "" }, .cache_key = shared_key, .method = .post, .header_storage = second_headers.storage, .accept = second_headers.accept, .content_type = second_headers.content_type, .session_id = second_headers.session_id, .streaming = false } } }, 0);
    const before_second = tracking.stats.total_allocated.load(.seq_cst);
    try second.configureRequest(&engine.transfer_pool_stats);
    try std.testing.expectEqual(before_second, tracking.stats.total_allocated.load(.seq_cst));
    // Same node address: the pooled sidecar was reused, not reallocated.
    try std.testing.expect(second.headers.? == &second.sidecar.?.header_nodes[0]);
    try std.testing.expect(second.headers.? == &first.sidecar.?.header_nodes[0]);
    const second_lines = callbacks.slistLines(second.headers);
    try std.testing.expectEqual(@as(usize, 5), second_lines.count);
    try std.testing.expectEqualStrings("accept: text/event-stream", second_lines.lines[1]);
    try std.testing.expectEqualStrings("mcp-session-id: client-session-2", second_lines.lines[3]);
    engine.recycleTransfer(second);
}

test "lazy mcp sidecar is reset between requests and bounded by the idle cap" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 7, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };

    // A fresh slot never holds a sidecar (chat-only gateways retain nothing).
    const slot = try engine.acquireTransfer();
    try std.testing.expect(slot.sidecar == null);

    // First MCP use acquires one lazily.
    slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "", .catalog_ordinal = 0, .mcp_server_name = "server" }, .cache_key = .{ .generation_id = 1 }, .method = .post, .streaming = false } } }, 0);
    try slot.ensureSidecar();
    const sidecar = slot.sidecar.?;
    // Dirty the buffers as if a previous request left header/session data.
    @memset(&sidecar.session_id_buffer, 'x');
    @memset(&sidecar.header_scratch, 'y');
    engine.recycleTransfer(slot);

    // Recycle returns the sidecar to the bounded engine pool, reset (zeroed).
    try std.testing.expectEqual(@as(usize, 1), engine.idle_mcp_sidecars.items.len);
    const pooled = engine.idle_mcp_sidecars.items[0];
    try std.testing.expect(pooled == sidecar);
    try std.testing.expectEqual(@as(u8, 0), pooled.session_id_buffer[0]);
    try std.testing.expectEqual(@as(u8, 0), pooled.header_scratch[0]);

    // Re-acquiring on the next MCP request reuses the pooled, reset sidecar.
    const reused = try engine.acquireTransfer();
    reused.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "", .catalog_ordinal = 0, .mcp_server_name = "server" }, .cache_key = .{ .generation_id = 1 }, .method = .post, .streaming = false } } }, 0);
    try reused.ensureSidecar();
    try std.testing.expect(reused.sidecar.? == sidecar);
    engine.recycleTransfer(reused);

    // Exceeding the idle cap frees over-cap sidecars instead of retaining them.
    // All three requests reused the single pooled slot, so the engine pool
    // holds exactly the one reset sidecar.
    const extra = try engine.acquireTransfer();
    extra.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "", .catalog_ordinal = 0, .mcp_server_name = "server" }, .cache_key = .{ .generation_id = 1 }, .method = .post, .streaming = false } } }, 0);
    try extra.ensureSidecar();
    engine.recycleTransfer(extra);
    try std.testing.expectEqual(@as(usize, 1), engine.idle_mcp_sidecars.items.len);
    // A destroySlot on a slot still holding a sidecar frees it (the pool
    // keeps its other entries).
    const doomed = try engine.acquireTransfer();
    doomed.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "", .catalog_ordinal = 0, .mcp_server_name = "server" }, .cache_key = .{ .generation_id = 1 }, .method = .post, .streaming = false } } }, 0);
    try doomed.ensureSidecar();
    engine.destroySlot(doomed);
    try std.testing.expectEqual(@as(usize, 0), engine.idle_mcp_sidecars.items.len);
}

test "chat transfers never acquire an mcp sidecar" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 8, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    try engine.add(context, .{
        .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")),
        .client_protocol = .openai_chat,
        .upstream_protocol = .openai_chat,
        .operation = .{ .model = .{
            .target = .{ .url = "http://127.0.0.1/chat", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" },
            .cache_key = .{ .generation_id = 1 },
            .streaming = false,
        } },
    });
    try std.testing.expectEqual(@as(usize, 0), engine.idle_mcp_sidecars.items.len);
    _ = engine.cancel(context.token.request_id);
    try std.testing.expectEqual(@as(usize, 0), engine.idle_mcp_sidecars.items.len);
}

test "lazy sidecar keeps the slot storage and retained pool bounded" {
    // The MCP buffers (header scratch, inline nodes, session capture: ~21 KiB)
    // live in a lazy sidecar instead of every slot, and at most 64 idle
    // sidecars are retained per shard (~1.3 MiB). The slot itself stays under
    // 18 KiB, almost all of it the 16 KiB SSE usage scratch (17,368 bytes on
    // Linux x86-64, ReleaseFast). Soft bounds below pin the design, not exact
    // bytes (sizes are ABI/platform dependent).
    try std.testing.expect(@sizeOf(UpstreamTransfer) < 18 * 1024);
    try std.testing.expect(@sizeOf(transfer_mod.McpSidecar) > 16 * 1024);
    try std.testing.expectEqual(@as(usize, 64), max_idle_mcp_sidecars);
    try std.testing.expect(max_idle_mcp_sidecars < max_idle_transfers);
}

test "anthropic passthrough headers link a per-request chain and keep the cached provider list" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 9, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    const target = messages.ModelTarget{ .url = "http://127.0.0.1/anthropic", .auth_header_line = "x-api-key: account-anthropic", .extra_header_line = "anthropic-version: 2023-06-01", .upstream_protocol = .anthropic_messages, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" };
    const key = messages.ProviderCacheId{ .generation_id = 1, .provider_ordinal = 0 };

    // A request without client headers builds and caches the provider list.
    const plain = try engine.acquireTransfer();
    plain.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .anthropic_messages, .upstream_protocol = .anthropic_messages, .operation = .{ .model = .{ .target = target, .cache_key = key, .streaming = false } } }, 0);
    try plain.configureRequest(&engine.transfer_pool_stats);
    try std.testing.expect(plain.passthrough_headers == null);
    engine.recycleTransfer(plain);

    // The client's version replaces the account default; its beta is added.
    const overridden = try engine.acquireTransfer();
    try std.testing.expect(overridden == plain);
    overridden.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .anthropic_messages, .upstream_protocol = .anthropic_messages, .operation = .{ .model = .{ .target = target, .cache_key = key, .streaming = false, .anthropic_headers = try messages.AnthropicHeaders.init(std.testing.allocator, "2024-01-01", "tools-2024-04-04") } } }, 0);
    try overridden.configureRequest(&engine.transfer_pool_stats);
    const lines = callbacks.slistLines(overridden.passthrough_headers);
    try std.testing.expectEqual(@as(usize, 5), lines.count);
    try std.testing.expectEqualStrings("content-type: application/json", lines.lines[0]);
    try std.testing.expectEqualStrings("x-api-key: account-anthropic", lines.lines[1]);
    try std.testing.expectEqualStrings("anthropic-version: 2024-01-01", lines.lines[2]);
    try std.testing.expectEqualStrings("anthropic-beta: tools-2024-04-04", lines.lines[3]);
    try std.testing.expectEqualStrings("expect:", lines.lines[4]);
    // The cached provider list is untouched.
    const cached = callbacks.slistLines(overridden.headers);
    try std.testing.expectEqualStrings("anthropic-version: 2023-06-01", cached.lines[2]);
    engine.recycleTransfer(overridden);
    try std.testing.expect(overridden.passthrough_headers == null);

    // A beta without a version keeps the account's default version.
    const beta_only = try engine.acquireTransfer();
    beta_only.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .anthropic_messages, .upstream_protocol = .anthropic_messages, .operation = .{ .model = .{ .target = target, .cache_key = key, .streaming = false, .anthropic_headers = try messages.AnthropicHeaders.init(std.testing.allocator, "", "beta-one") } } }, 0);
    try beta_only.configureRequest(&engine.transfer_pool_stats);
    const beta_lines = callbacks.slistLines(beta_only.passthrough_headers);
    try std.testing.expectEqual(@as(usize, 5), beta_lines.count);
    try std.testing.expectEqualStrings("anthropic-version: 2023-06-01", beta_lines.lines[2]);
    try std.testing.expectEqualStrings("anthropic-beta: beta-one", beta_lines.lines[3]);
    engine.recycleTransfer(beta_only);

    // The next plain request reuses the cached list built by the first one.
    const reused = try engine.acquireTransfer();
    reused.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")), .client_protocol = .anthropic_messages, .upstream_protocol = .anthropic_messages, .operation = .{ .model = .{ .target = target, .cache_key = key, .streaming = false } } }, 0);
    try reused.configureRequest(&engine.transfer_pool_stats);
    try std.testing.expectEqual(@as(usize, 1), engine.transferPoolStats().header_lists_reused);
    try std.testing.expectEqual(@as(usize, 0), engine.transferPoolStats().header_lists_freed);
    engine.recycleTransfer(reused);
}

test "mcp header list forwards the protocol version and last event id" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 10, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    const meta = try messages.McpRouteMeta.init(std.testing.allocator, "tools", .{ .accept = "text/event-stream", .session_id = "client-session-1", .protocol_version = "2025-06-18", .last_event_id = "stream-7:42" });
    const slot = try engine.acquireTransfer();
    slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{
        .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "authorization: Bearer mcp-key", .catalog_ordinal = 0, .mcp_server_name = "tools" },
        .cache_key = .{ .generation_id = 1 },
        .method = .get,
        .streaming = true,
        .header_storage = meta.storage,
        .accept = meta.accept,
        .content_type = meta.content_type,
        .session_id = meta.session_id,
        .protocol_version = meta.protocol_version,
        .last_event_id = meta.last_event_id,
    } } }, 0);
    try slot.configureRequest(&engine.transfer_pool_stats);
    const lines = callbacks.slistLines(slot.headers);
    try std.testing.expectEqual(@as(usize, 6), lines.count);
    try std.testing.expectEqualStrings("accept: text/event-stream", lines.lines[0]);
    try std.testing.expectEqualStrings("authorization: Bearer mcp-key", lines.lines[1]);
    try std.testing.expectEqualStrings("mcp-session-id: client-session-1", lines.lines[2]);
    try std.testing.expectEqualStrings("mcp-protocol-version: 2025-06-18", lines.lines[3]);
    try std.testing.expectEqualStrings("last-event-id: stream-7:42", lines.lines[4]);
    try std.testing.expectEqualStrings("expect:", lines.lines[5]);
    engine.recycleTransfer(slot);
}

test "mcp header scratch holds every forwarded line a maximal request head can carry" {
    // Forwarded client lines are never longer than their downstream spelling,
    // so their sum is bounded by the request head; the scratch adds the
    // largest catalog auth line and the static lines with their NULs.
    const static_lines = "content-type: application/json".len + 1 + "expect:".len + 1;
    const required = http.max_header_bytes + catalog.max_mcp_auth_line_bytes + 1 + static_lines;
    try std.testing.expect(transfer_mod.max_mcp_header_scratch_bytes >= required);
}

test "header callback accepts a bare LF header block terminator" {
    var transfer = UpstreamTransfer{ .allocator = std.testing.allocator, .easy = undefined, .sink = undefined };
    const lines = [_][]const u8{ "HTTP/1.1 200 OK\n", "content-type: application/json\n", "\n" };
    for (lines) |line| {
        var buffer: [64]u8 = undefined;
        @memcpy(buffer[0..line.len], line);
        try std.testing.expectEqual(line.len, callbacks.headerCallback(&buffer, 1, line.len, &transfer));
    }
    try std.testing.expectEqual(@as(u16, 200), transfer.status);
    try std.testing.expectEqual(messages.ContentType.application_json, transfer.content_type);
    try std.testing.expect(transfer.headers_complete);
}

test "header callback rejects an upstream mcp session id outside visible ASCII" {
    const Sink = struct {
        fn emit(_: *anyopaque, _: messages.RequestContext, _: messages.EventData, _: ?*records.RequestMetrics) !void {}
    };
    var sink_context: u8 = 0;
    var engine = try UpstreamTransport.init(std.testing.allocator, .{ .context = &sink_context, .emitFn = Sink.emit });
    defer engine.deinit();
    const context = messages.RequestContext{ .token = .{ .request_id = 11, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    const slot = try engine.acquireTransfer();
    defer engine.recycleTransfer(slot);
    slot.begin(context, .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "")), .client_protocol = .mcp_jsonrpc, .upstream_protocol = .mcp_streamable_http, .operation = .{ .mcp = .{ .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "", .catalog_ordinal = 0, .mcp_server_name = "mock-server" }, .cache_key = .{ .generation_id = 1 }, .method = .get, .streaming = true } } }, 0);
    try slot.ensureSidecar();

    // An empty value is ignored.
    var empty_line = "mcp-session-id: \r\n".*;
    try std.testing.expectEqual(@as(usize, empty_line.len), callbacks.headerCallback(&empty_line, 1, empty_line.len, slot));
    try std.testing.expect(slot.session_id_header == null);
    // A bare CR (or any byte outside 0x21..0x7E) fails the transfer instead of
    // being copied into the downstream head.
    var injected_line = "mcp-session-id: abc\rinjected: yes\r\n".*;
    try std.testing.expectEqual(@as(usize, 0), callbacks.headerCallback(&injected_line, 1, injected_line.len, slot));
    try std.testing.expect(slot.callback_error.? == error.InvalidUpstreamHeader);
    try std.testing.expect(slot.session_id_header == null);
    slot.callback_error = null;
    var space_line = "mcp-session-id: abc def\r\n".*;
    try std.testing.expectEqual(@as(usize, 0), callbacks.headerCallback(&space_line, 1, space_line.len, slot));
    slot.callback_error = null;
    var valid_line = "mcp-session-id: 1868a90c-4f8b~!\r\n".*;
    try std.testing.expectEqual(@as(usize, valid_line.len), callbacks.headerCallback(&valid_line, 1, valid_line.len, slot));
    try std.testing.expectEqualStrings("1868a90c-4f8b~!", slot.session_id_header.?);
}
