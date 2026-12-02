const std = @import("std");
const linux = std.os.linux;
const platform = @import("kosmoy-gateway-platform");
const process_signals = platform.process_signals;
const sys = platform.linux;
const telemetry = @import("kosmoy-gateway-telemetry");
const time = @import("kosmoy-gateway-time");

const c = @cImport({
    @cInclude("curl/curl.h");
});

pub const max_batch_records = 512;
// A batch is sent at most this many times in total. The waits between
// attempts double from `retry_base_ns`: 250, 500, 1,000 and 2,000 ms.
const max_attempts = 5;
const retry_base_ns = 250 * std.time.ns_per_ms;

pub const Config = struct {
    url: []const u8,
    token: []const u8,
};

const UsageEvent = struct {
    schema_version: u8 = 2,
    event_id: []const u8,
    process_instance_id: []const u8,
    request_sequence: u64,
    requested_at: []const u8,
    gateway_id: []const u8,
    credential_id: []const u8,
    model_name: ?[]const u8,
    provider_account_id: ?[]const u8,
    model_remote_id: ?[]const u8,
    provider_kind: ?[]const u8,
    api_surface: ?[]const u8,
    usage_dialect: ?[]const u8,
    pricing_calculator: ?[]const u8,
    usage_status: []const u8,
    raw_usage: ?std.json.Value,
    provider_reported_total: ?f64,
    provider_reported_cost: ?[]const u8 = null,
    provider_reported_currency: ?[]const u8 = null,
    mcp_server_name: ?[]const u8,
    outcome: []const u8,
    streaming: bool,
    downstream_status: ?u16,
    upstream_status: ?u16,
    request_bytes: u64,
    response_bytes: u64,
    prompt_tokens: ?u64,
    cached_prompt_tokens: ?u64,
    completion_tokens: ?u64,
    queue_wait_us: ?u64,
    preparation_us: ?u64,
    transfer_us: ?u64,
    first_byte_us: ?u64,
    downstream_write_us: ?u64,
    end_to_end_us: ?u64,
};

const UsageBatch = struct { events: []const UsageEvent };

pub const Flusher = struct {
    allocator: std.mem.Allocator,
    engine: *telemetry.MetricsEngine,
    url: [:0]u8,
    authorization: [:0]u8,
    easy: *c.CURL,
    headers: *c.curl_slist,
    stop_fd: sys.Fd,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),

    pub fn init(allocator: std.mem.Allocator, engine: *telemetry.MetricsEngine, config: Config) !*Flusher {
        const self = try allocator.create(Flusher);
        errdefer allocator.destroy(self);
        const url = try allocator.dupeZ(u8, config.url);
        errdefer allocator.free(url);
        const authorization = try std.fmt.allocPrintSentinel(allocator, "Authorization: Bearer {s}", .{config.token}, 0);
        errdefer allocator.free(authorization);
        const easy = c.curl_easy_init() orelse return error.CurlEasyInitFailed;
        errdefer c.curl_easy_cleanup(easy);
        var headers: ?*c.curl_slist = null;
        headers = c.curl_slist_append(headers, authorization.ptr) orelse return error.CurlHeaderAllocationFailed;
        errdefer c.curl_slist_free_all(headers);
        headers = c.curl_slist_append(headers, "Content-Type: application/json") orelse return error.CurlHeaderAllocationFailed;
        if (c.curl_easy_setopt(easy, c.CURLOPT_URL, url.ptr) != c.CURLE_OK) return error.CurlOptionFailed;
        if (c.curl_easy_setopt(easy, c.CURLOPT_HTTPHEADER, headers) != c.CURLE_OK) return error.CurlOptionFailed;
        if (c.curl_easy_setopt(easy, c.CURLOPT_TIMEOUT_MS, @as(c_long, 10_000)) != c.CURLE_OK) return error.CurlOptionFailed;
        if (c.curl_easy_setopt(easy, c.CURLOPT_NOSIGNAL, @as(c_long, 1)) != c.CURLE_OK) return error.CurlOptionFailed;
        const stop_fd = try sys.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        errdefer sys.close(stop_fd);
        self.* = .{
            .allocator = allocator,
            .engine = engine,
            .url = url,
            .authorization = authorization,
            .easy = easy,
            .headers = headers.?,
            .stop_fd = stop_fd,
        };
        return self;
    }

    pub fn start(self: *Flusher, signal_mask: *const process_signals.TerminationSignalMask) !void {
        try signal_mask.requireForThreadCreation();
        if (self.thread != null) return error.AlreadyStarted;
        self.stopping.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
    }

    pub fn stopAndJoin(self: *Flusher) void {
        const thread = self.thread orelse return;
        self.stopping.store(true, .release);
        sys.wake(self.stop_fd);
        thread.join();
        self.thread = null;
    }

    pub fn deinit(self: *Flusher) void {
        self.stopAndJoin();
        sys.close(self.stop_fd);
        c.curl_slist_free_all(self.headers);
        c.curl_easy_cleanup(self.easy);
        self.allocator.free(self.authorization);
        self.allocator.free(self.url);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    fn threadMain(self: *Flusher) void {
        self.run();
    }

    fn run(self: *Flusher) void {
        var poll_fds = [_]std.posix.pollfd{
            .{ .fd = self.engine.event_fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = self.stop_fd, .events = std.posix.POLL.IN, .revents = 0 },
        };
        var storage: [max_batch_records]*telemetry.RequestMetrics = undefined;
        var held: []*telemetry.RequestMetrics = &.{};
        var failures: usize = 0;
        var backoff_ns: u64 = 0;

        while (true) {
            if (held.len == 0) held = storage[0..self.engine.drain(&storage)];
            if (held.len > 0) {
                const outcome = self.postBatch(held);
                if (outcome == .accepted) {
                    destroyAll(held);
                    held = &.{};
                    failures = 0;
                    backoff_ns = 0;
                    continue;
                }
                _ = self.engine.flush_transactions_failed.fetchAdd(1, .monotonic);
                if (outcome == .rejected) {
                    _ = self.engine.batches_rejected.fetchAdd(1, .monotonic);
                    _ = self.engine.records_rejected.fetchAdd(held.len, .monotonic);
                    destroyAll(held);
                    held = &.{};
                    failures = 0;
                    backoff_ns = 0;
                    continue;
                }
                failures += 1;
                if (failures >= max_attempts) {
                    _ = self.engine.batches_dropped_retry_exhausted.fetchAdd(1, .monotonic);
                    _ = self.engine.records_dropped_retry_exhausted.fetchAdd(held.len, .monotonic);
                    destroyAll(held);
                    held = &.{};
                    failures = 0;
                    backoff_ns = 0;
                    continue;
                }
                _ = self.engine.flush_retry_attempts.fetchAdd(1, .monotonic);
                backoff_ns = if (backoff_ns == 0) retry_base_ns else backoff_ns * 2;
                if (self.awaitStop(backoff_ns)) break;
                continue;
            }
            if (self.stopping.load(.acquire)) break;
            _ = std.posix.poll(&poll_fds, 250) catch continue;
            if (poll_fds[1].revents & std.posix.POLL.IN != 0) {
                sys.drainEventFd(self.stop_fd);
                break;
            }
            if (poll_fds[0].revents & std.posix.POLL.IN != 0) sys.drainEventFd(self.engine.event_fd);
        }

        if (held.len > 0) {
            if (self.postBatch(held) != .accepted) _ = self.engine.final_flush_dropped_records.fetchAdd(held.len, .monotonic);
            destroyAll(held);
        }
        const final = storage[0..self.engine.drain(&storage)];
        if (final.len > 0) {
            if (self.postBatch(final) != .accepted) _ = self.engine.final_flush_dropped_records.fetchAdd(final.len, .monotonic);
            destroyAll(final);
        }
    }

    fn awaitStop(self: *Flusher, duration_ns: u64) bool {
        var fds = [_]std.posix.pollfd{.{ .fd = self.stop_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const timeout_ms: i32 = @intCast(@min(duration_ns / std.time.ns_per_ms, std.math.maxInt(i32)));
        _ = std.posix.poll(&fds, timeout_ms) catch return self.stopping.load(.acquire);
        if (fds[0].revents & std.posix.POLL.IN != 0) sys.drainEventFd(self.stop_fd);
        return self.stopping.load(.acquire);
    }

    fn postBatch(self: *Flusher, records: []*telemetry.RequestMetrics) PostOutcome {
        const body = buildBatchBody(self.allocator, records) catch return .retry;
        defer self.allocator.free(body);
        return self.postJson(body);
    }

    fn postJson(self: *Flusher, body: []const u8) PostOutcome {
        if (c.curl_easy_setopt(self.easy, c.CURLOPT_POSTFIELDS, body.ptr) != c.CURLE_OK) return .retry;
        if (c.curl_easy_setopt(self.easy, c.CURLOPT_POSTFIELDSIZE_LARGE, @as(c.curl_off_t, @intCast(body.len))) != c.CURLE_OK) return .retry;
        if (c.curl_easy_perform(self.easy) != c.CURLE_OK) return .retry;
        var status_code: c_long = 0;
        if (c.curl_easy_getinfo(self.easy, c.CURLINFO_RESPONSE_CODE, &status_code) != c.CURLE_OK) return .retry;
        return classifyStatus(status_code);
    }
};

const PostOutcome = enum { accepted, retry, rejected };

// 202 is the only success. A 4xx other than 408 (request timeout) and 429
// (too many requests) means the control plane refused this exact batch, so
// resending it cannot succeed: it is dropped at once instead of retried.
// Transport failures and every other status are retried.
fn classifyStatus(status_code: c_long) PostOutcome {
    if (status_code == 202) return .accepted;
    if (status_code >= 400 and status_code < 500 and status_code != 408 and status_code != 429) return .rejected;
    return .retry;
}

// Serialize one usage wire v2 batch. Every event must satisfy the control
// plane's schema, because one invalid event makes it reject the whole batch:
// usage the gateway cannot transmit (unparsable or over the byte bound) is
// sent as `overflow` without `raw_usage`, statuses outside 100..599 are
// omitted, and provider-reported values are non-negative by construction.
fn buildBatchBody(allocator: std.mem.Allocator, records: []*telemetry.RequestMetrics) ![]u8 {
    var events: [max_batch_records]UsageEvent = undefined;
    var event_ids: [max_batch_records][36]u8 = undefined;
    var process_ids: [max_batch_records][36]u8 = undefined;
    var requested_at: [max_batch_records][]u8 = undefined;
    var initialized: usize = 0;
    var parsed_raw: [max_batch_records]?std.json.Parsed(std.json.Value) = [_]?std.json.Parsed(std.json.Value){null} ** max_batch_records;
    defer for (&parsed_raw) |*value| if (value.*) |*parsed| parsed.deinit();
    defer for (requested_at[0..initialized]) |value| allocator.free(value);

    for (records, 0..) |record, index| {
        const reported = telemetry.providerReported(record.raw_usage.value(), record.usageDialect());
        formatEventId(&event_ids[index], record.process_instance_id, record.request_sequence);
        formatUuid(&process_ids[index], record.process_instance_id);
        requested_at[index] = try time.formatIsoMicros(allocator, record.requested_at_ms * 1000);
        initialized += 1;
        events[index] = .{
            .event_id = &event_ids[index],
            .process_instance_id = &process_ids[index],
            .request_sequence = record.request_sequence,
            .requested_at = requested_at[index],
            .gateway_id = record.gatewayId(),
            .credential_id = record.credentialId(),
            .model_name = optionalString(record.modelName()),
            .provider_account_id = optionalString(record.providerAccountId()),
            .model_remote_id = optionalString(record.modelRemoteId()),
            .provider_kind = if (record.providerKind()) |kind| @tagName(kind) else null,
            .api_surface = optionalString(record.apiSurface()),
            .usage_dialect = optionalString(record.usageDialect()),
            .pricing_calculator = optionalString(record.pricingCalculator()),
            .usage_status = switch (record.raw_usage.status) {
                .null_value => "absent",
                else => @tagName(record.raw_usage.status),
            },
            .raw_usage = if (record.raw_usage.value()) |raw| blk: {
                parsed_raw[index] = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch break :blk null;
                break :blk parsed_raw[index].?.value;
            } else null,
            .provider_reported_total = reported.total,
            .provider_reported_cost = reported.cost,
            .provider_reported_currency = reported.currency,
            .mcp_server_name = record.mcpServerName(),
            .outcome = @tagName(record.outcome),
            .streaming = record.streaming,
            .downstream_status = optionalStatus(record.downstream_status),
            .upstream_status = optionalStatus(record.upstream_status),
            .request_bytes = record.request_body_bytes,
            .response_bytes = record.response_body_bytes,
            // Overflowed counters are unrepresentable in the backend's
            // signed 64-bit token columns; omit them entirely for overflow
            // records so a single extreme provider response cannot poison a
            // batch. The overflow status already communicates the boundary.
            .prompt_tokens = if (record.usage.overflowed) null else if (record.usage.prompt_present) record.usage.prompt_tokens else null,
            .cached_prompt_tokens = if (record.usage.overflowed) null else if (record.usage.cached_present) record.usage.cached_prompt_tokens else null,
            .completion_tokens = if (record.usage.overflowed) null else if (record.usage.completion_present) record.usage.completion_tokens else null,
            .queue_wait_us = durationUs(record.t_submit_ns, record.t_dequeue_ns),
            .preparation_us = durationUs(record.t_dequeue_ns, record.t_prepare_ns),
            .transfer_us = durationUs(record.t_transfer_start_ns, record.t_transfer_end_ns),
            .first_byte_us = durationUs(record.t_transfer_start_ns, record.t_first_byte_ns),
            .downstream_write_us = durationUs(record.t_head_ns, record.t_drained_ns),
            .end_to_end_us = durationUs(record.t_frame_ns, record.t_drained_ns),
        };
    }
    // The records are left unchanged: a retried batch recomputes the same
    // statuses, and the provider-reported cost above borrows the record's
    // captured usage bytes until the body is serialized.
    for (events[0..records.len], records) |*event, record| {
        if (event.raw_usage) |raw| {
            const serialized = try std.json.Stringify.valueAlloc(allocator, raw, .{});
            defer allocator.free(serialized);
            if (serialized.len > telemetry.max_raw_usage_bytes) {
                event.raw_usage = null;
                event.usage_status = "overflow";
            }
        } else if (record.raw_usage.value() != null) {
            // Captured usage that is not valid JSON cannot be sent as
            // `raw_usage`, and captured usage without `raw_usage` is not
            // `complete` or `partial`: report it as `overflow`.
            event.usage_status = "overflow";
        }
    }
    return std.json.Stringify.valueAlloc(
        allocator,
        UsageBatch{ .events = events[0..records.len] },
        .{ .emit_null_optional_fields = false },
    );
}

fn destroyAll(records: []*telemetry.RequestMetrics) void {
    for (records) |record| record.destroy();
}

fn optionalString(value: []const u8) ?[]const u8 {
    return if (value.len == 0) null else value;
}

// The control plane accepts HTTP statuses 100..599 only; 0 means no status
// was observed, and a provider's out-of-range status line is not reported.
fn optionalStatus(value: u16) ?u16 {
    return if (value < 100 or value > 599) null else value;
}

fn durationUs(start: u64, finish: u64) ?u64 {
    if (start == 0 or finish == 0 or finish < start) return null;
    return (finish - start) / std.time.ns_per_us;
}

fn formatEventId(out: *[36]u8, process_id: [16]u8, sequence: u64) void {
    var value = process_id;
    for (0..8) |index| value[8 + index] ^= @truncate(sequence >> @intCast((7 - index) * 8));
    formatUuid(out, value);
}

fn formatUuid(out: *[36]u8, value: [16]u8) void {
    const hex = "0123456789abcdef";
    var output_index: usize = 0;
    for (value, 0..) |byte, index| {
        if (index == 4 or index == 6 or index == 8 or index == 10) {
            out[output_index] = '-';
            output_index += 1;
        }
        out[output_index] = hex[byte >> 4];
        out[output_index + 1] = hex[byte & 0x0f];
        output_index += 2;
    }
}

test "Flusher initializes and releases resources" {
    var engine: telemetry.MetricsEngine = undefined;
    const flusher = try Flusher.init(std.testing.allocator, &engine, .{
        .url = "http://127.0.0.1/internal/v1/usage-events",
        .token = "test-runtime-token",
    });
    flusher.deinit();
}

test "batch body never carries an event the control plane schema rejects" {
    const allocator = std.testing.allocator;
    telemetry.initProcessIdentity();
    var created: [3]*telemetry.RequestMetrics = undefined;
    var count: usize = 0;
    defer for (created[0..count]) |record| record.destroy();

    // Captured usage that is not valid JSON.
    created[count] = try telemetry.RequestMetrics.create(allocator, 1, "gateway");
    count += 1;
    created[0].raw_usage.capture(allocator, "{\"prompt_tokens\":NaN}", false);
    created[0].upstream_status = 200;
    created[0].downstream_status = 200;
    // A provider status line outside 100..599.
    created[count] = try telemetry.RequestMetrics.create(allocator, 2, "gateway");
    count += 1;
    created[1].upstream_status = 999;
    created[1].downstream_status = 502;
    // Valid captured usage.
    created[count] = try telemetry.RequestMetrics.create(allocator, 3, "gateway");
    count += 1;
    created[2].raw_usage.capture(allocator, "{\"prompt_tokens\":3}", false);
    created[2].upstream_status = 42;

    const body = try buildBatchBody(allocator, created[0..count]);
    defer allocator.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const events = parsed.value.object.get("events").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), events.len);

    try std.testing.expectEqualStrings("overflow", events[0].object.get("usage_status").?.string);
    try std.testing.expect(events[0].object.get("raw_usage") == null);
    try std.testing.expectEqual(@as(i64, 200), events[0].object.get("upstream_status").?.integer);

    try std.testing.expect(events[1].object.get("upstream_status") == null);
    try std.testing.expectEqual(@as(i64, 502), events[1].object.get("downstream_status").?.integer);
    try std.testing.expectEqualStrings("absent", events[1].object.get("usage_status").?.string);

    try std.testing.expectEqualStrings("complete", events[2].object.get("usage_status").?.string);
    try std.testing.expectEqual(@as(i64, 3), events[2].object.get("raw_usage").?.object.get("prompt_tokens").?.integer);
    try std.testing.expect(events[2].object.get("upstream_status") == null);
    try std.testing.expect(events[2].object.get("downstream_status") == null);
}

test "only 408 and 429 among client errors are retried" {
    try std.testing.expectEqual(PostOutcome.accepted, classifyStatus(202));
    try std.testing.expectEqual(PostOutcome.rejected, classifyStatus(400));
    try std.testing.expectEqual(PostOutcome.rejected, classifyStatus(401));
    try std.testing.expectEqual(PostOutcome.rejected, classifyStatus(422));
    try std.testing.expectEqual(PostOutcome.retry, classifyStatus(408));
    try std.testing.expectEqual(PostOutcome.retry, classifyStatus(429));
    try std.testing.expectEqual(PostOutcome.retry, classifyStatus(200));
    try std.testing.expectEqual(PostOutcome.retry, classifyStatus(500));
    try std.testing.expectEqual(PostOutcome.retry, classifyStatus(503));
    try std.testing.expectEqual(PostOutcome.retry, classifyStatus(0));
}

// Minimal control-plane stand-in: answers every request with one status and
// counts the requests until told to stop.
const FakeUsageEndpoint = struct {
    listen_fd: std.posix.fd_t,
    port: u16,
    status_line: []const u8,
    requests: std.atomic.Value(usize) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),

    fn init(self: *FakeUsageEndpoint, status_line: []const u8) !void {
        const fd: i32 = @intCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
        if (linux.errno(@intCast(fd)) != .SUCCESS) return error.ListenFailed;
        errdefer _ = linux.close(fd);
        var addr = linux.sockaddr.in{ .family = linux.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }), .zero = [_]u8{0} ** 8 };
        if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.ListenFailed;
        if (linux.errno(linux.listen(fd, 8)) != .SUCCESS) return error.ListenFailed;
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        if (linux.errno(linux.getsockname(fd, @ptrCast(&addr), &len)) != .SUCCESS) return error.ListenFailed;
        self.* = .{ .listen_fd = fd, .port = std.mem.bigToNative(u16, addr.port), .status_line = status_line };
    }

    fn serve(self: *FakeUsageEndpoint) void {
        while (!self.stopping.load(.acquire)) {
            var poll_fd = [_]linux.pollfd{.{ .fd = self.listen_fd, .events = linux.POLL.IN, .revents = 0 }};
            const ready = linux.poll(&poll_fd, 1, 50);
            if (linux.errno(ready) != .SUCCESS or ready == 0) continue;
            const accepted = linux.accept4(self.listen_fd, null, null, linux.SOCK.CLOEXEC);
            if (linux.errno(accepted) != .SUCCESS) continue;
            const client: i32 = @intCast(accepted);
            defer _ = linux.close(client);
            if (!readRequest(client)) continue;
            _ = self.requests.fetchAdd(1, .acq_rel);
            _ = linux.write(client, self.status_line.ptr, self.status_line.len);
        }
    }

    // Reads one request head plus its Content-Length body.
    fn readRequest(fd: i32) bool {
        var buffer: [256 * 1024]u8 = undefined;
        var length: usize = 0;
        while (length < buffer.len) {
            var poll_fd = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            const ready = linux.poll(&poll_fd, 1, 5000);
            if (linux.errno(ready) != .SUCCESS or ready == 0) return false;
            const rc = linux.read(fd, buffer[length..].ptr, buffer.len - length);
            if (linux.errno(rc) != .SUCCESS or rc == 0) return false;
            length += rc;
            const head_end = std.mem.indexOf(u8, buffer[0..length], "\r\n\r\n") orelse continue;
            const marker = "content-length: ";
            const at = std.ascii.indexOfIgnoreCase(buffer[0..head_end], marker) orelse return false;
            const value_end = std.mem.indexOfPos(u8, buffer[0 .. head_end + 2], at, "\r\n") orelse return false;
            const body_len = std.fmt.parseUnsigned(usize, buffer[at + marker.len .. value_end], 10) catch return false;
            if (length >= head_end + 4 + body_len) return true;
        }
        return false;
    }
};

test "a batch the control plane rejects with 422 is dropped without retries" {
    const allocator = std.testing.allocator;
    telemetry.initProcessIdentity();
    var endpoint: FakeUsageEndpoint = undefined;
    try endpoint.init("HTTP/1.1 422 Unprocessable Entity\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
    defer _ = linux.close(endpoint.listen_fd);
    const server = try std.Thread.spawn(.{}, FakeUsageEndpoint.serve, .{&endpoint});
    defer {
        endpoint.stopping.store(true, .release);
        server.join();
    }

    var engine = try telemetry.MetricsEngine.init(allocator, 1, 0);
    defer engine.deinit();
    try engine.start();
    engine.submit(engine.laneForShard(0), try telemetry.RequestMetrics.create(allocator, 1, "gateway"));

    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{}/internal/v1/usage-events", .{endpoint.port});
    const flusher = try Flusher.init(allocator, &engine, .{ .url = url, .token = "test-runtime-token" });
    defer flusher.deinit();
    // The process signal mask is irrelevant here; start the thread directly.
    flusher.thread = try std.Thread.spawn(.{}, Flusher.threadMain, .{flusher});

    const deadline = sys.monotonicNs() + 5 * std.time.ns_per_s;
    while (engine.batchesRejected() == 0 and sys.monotonicNs() < deadline) {
        var pause = linux.timespec{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = linux.nanosleep(&pause, null);
    }
    try std.testing.expectEqual(@as(u64, 1), engine.batchesRejected());
    try std.testing.expectEqual(@as(u64, 1), engine.recordsRejected());
    // Longer than the first retry backoff: a retried batch would arrive again.
    var settle = linux.timespec{ .sec = 0, .nsec = 400 * std.time.ns_per_ms };
    _ = linux.nanosleep(&settle, null);
    try std.testing.expectEqual(@as(usize, 1), endpoint.requests.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), engine.flushRetryAttempts());
    try std.testing.expectEqual(@as(u64, 0), engine.batchesDroppedRetryExhausted());
}

test "an oversized re-serialized raw usage leaves the record intact for the reported cost" {
    // OpenRouter's reported `cost` is a slice of the record's captured usage
    // bytes. Captured usage that grows past 16 KiB on re-serialization (each
    // `1e300` is written back as a 301-digit integer) is sent as `overflow`,
    // and the record itself must stay unchanged: freeing its captured usage
    // here would leave the cost pointing at freed memory, and a retried batch
    // must compute the same event again.
    const allocator = std.testing.allocator;
    telemetry.initProcessIdentity();
    var raw: std.ArrayListUnmanaged(u8) = .empty;
    defer raw.deinit(allocator);
    try raw.appendSlice(allocator, "{\"usage\":{\"prompt_tokens\":10,\"cost\":0.0012345");
    for (0..64) |index| try raw.print(allocator, ",\"n{d}\":1e300", .{index});
    try raw.appendSlice(allocator, "}}");

    const record = try telemetry.RequestMetrics.create(allocator, 1, "gateway");
    defer record.destroy();
    record.setAttribution(.{ .model = .{
        .model_name = "router-model",
        .provider_account_id = "router",
        .model_remote_id = "router-remote",
        .provider_kind = .openai_compatible,
        .api_surface = "openai_chat",
        .usage_dialect = "openrouter_chat.v1",
        .pricing_calculator = "openrouter_chat.v1",
    } }, .{});
    telemetry.captureRawUsage(allocator, raw.items, .openai_chat, &record.raw_usage);
    const captured = record.raw_usage.value() orelse return error.UsageNotCaptured;
    try std.testing.expect(captured.len < telemetry.max_raw_usage_bytes);

    var records = [_]*telemetry.RequestMetrics{record};
    const body = try buildBatchBody(allocator, &records);
    defer allocator.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const event = parsed.value.object.get("events").?.array.items[0].object;
    try std.testing.expectEqualStrings("overflow", event.get("usage_status").?.string);
    try std.testing.expect(event.get("raw_usage") == null);
    try std.testing.expectEqualStrings("0.0012345", event.get("provider_reported_cost").?.string);
    try std.testing.expectEqualStrings("USD", event.get("provider_reported_currency").?.string);

    // The record is unchanged, so a retry rebuilds the identical event.
    try std.testing.expect(record.raw_usage.status == .complete);
    try std.testing.expectEqualStrings(captured, record.raw_usage.value().?);
}
