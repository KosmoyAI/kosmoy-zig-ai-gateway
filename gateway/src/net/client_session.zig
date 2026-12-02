const std = @import("std");
const types = @import("kosmoy-gateway-platform");
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const records = @import("kosmoy-gateway-telemetry");

// ClientSession is deliberately a small state machine.
//
// The shard looks at this enum before doing work because epoll readiness can be
// stale: a read event may arrive after the request was already queued, or a write
// event may arrive after close.  State checks make those races harmless without
// sharing the session with other threads.
pub const ClientSessionState = enum {
    reading,
    queued,
    writing,
};

pub const EpollInterest = enum {
    reading,
    paused,
    writing,
};

pub const ClientSession = struct {
    fd: types.Fd,
    state: ClientSessionState = .reading,
    epoll_interest: EpollInterest = .reading,
    read_buf: std.ArrayListUnmanaged(u8) = .empty,
    output: std.ArrayListUnmanaged(OutputChunk) = .empty,
    output_head: usize = 0,
    keep_alive: bool = false,
    token: ?@import("kosmoy-gateway-upstream").messages.RequestToken = null,
    // Client protocol of the currently routed request. Set at route match;
    // carried on the session so gateway-local error bodies and the 401 body
    // can dispatch without any provider state. Distinct from the upstream
    // protocol of the resolved target (`metrics_stamps.upstream_protocol`).
    client_protocol: @import("kosmoy-gateway-upstream").messages.ClientProtocol = .openai_chat,
    authenticated_gateway: ?virtual_gateway.Handle = null,
    // Owned dup of the authenticated API-key id (<= jwt.max_identity_bytes),
    // set at the first successful authentication on this session and valid
    // for every keep-alive/pipelined request that follows. Freed in deinit.
    authenticated_credential_id: []u8 = &.{},
    response_head_committed: bool = false,
    upstream_chunked: bool = false,
    stream_ending: bool = false,
    write_progress_ns: u64 = 0,
    // Total bytes of every output part currently queued, owned or borrowed.
    // The shard charges this against per-connection and per-shard output
    // budgets and subtracts it when a record is released.
    output_bytes: usize = 0,
    // Set to false when a session produces output but is not yet in the
    // shard's pending-write drain list. The shard uses it to deduplicate
    // membership without scanning the list.
    pending_write: bool = false,
    // Monotonic time of the most recent downstream read or accept. Drives the
    // optional read-idle close and the idle buffer-trim scan.
    last_read_ns: u64 = 0,
    // Index into the owning shard's session directory (the maintenance-scan
    // cursor structure). Meaningful only while the session is live.
    directory_index: u32 = 0,
    // True while this session is queued in the shard's `redispatch_pending`
    // list (pipeline-redispatch per-turn budget deferral). Cleared when
    // the redispatch runs.
    redispatch_queued: bool = false,
    // GatewayShard half of per-request telemetry. Set at submission, cleared when the
    // request terminal state is reached. Only mutated by the owning shard.
    metrics_stamps: MetricsStamps = .{},
    // Telemetry record awaiting finalization once the terminal response drains.
    // Owned by the shard; finalized in flushClientOutput or closeSession.
    pending_metrics: ?*records.RequestMetrics = null,

    pub fn enqueue(self: *ClientSession, allocator: std.mem.Allocator, chunk: OutputChunk) !void {
        try self.output.append(allocator, chunk);
        self.output_bytes += chunk.outputBytes();
    }

    // Enqueue a chunk whose parts are owned by the caller, taking ownership on
    // success. On failure the chunk's owned parts are freed here so callers do
    // not repeat the free-and-close dance at every enqueue site.
    pub fn enqueueOwned(self: *ClientSession, allocator: std.mem.Allocator, chunk: OutputChunk) !void {
        var owned = chunk;
        self.enqueue(allocator, owned) catch |err| {
            owned.deinit(allocator);
            return err;
        };
    }

    pub fn matchesToken(self: *const ClientSession, token: @import("kosmoy-gateway-upstream").messages.RequestToken) bool {
        const current = self.token orelse return false;
        return current.request_id == token.request_id and current.preparer_id == token.preparer_id;
    }

    pub fn upstreamFailureAction(self: *const ClientSession) UpstreamFailureAction {
        return if (self.response_head_committed) .close_after_drain else .send_gateway_error;
    }

    pub fn markWriting(self: *ClientSession, now_ns: u64) void {
        self.state = .writing;
        self.write_progress_ns = now_ns;
    }

    pub fn writeStalled(self: *const ClientSession, now_ns: u64, timeout_ns: u64) bool {
        return self.state == .writing and now_ns -| self.write_progress_ns >= timeout_ns;
    }

    pub fn currentOutput(self: *ClientSession) ?*OutputChunk {
        if (self.output_head >= self.output.items.len) return null;
        return &self.output.items[self.output_head];
    }

    pub fn releaseCurrent(self: *ClientSession, allocator: std.mem.Allocator) usize {
        const chunk = &self.output.items[self.output_head];
        const credit = chunk.credit;
        self.output_bytes -|= chunk.outputBytes();
        chunk.deinit(allocator);
        self.output_head += 1;
        if (self.output_head == self.output.items.len) {
            self.output.items.len = 0;
            self.output_head = 0;
        }
        return credit;
    }

    pub fn outputVectors(self: *const ClientSession, vectors: []std.posix.iovec_const) usize {
        var vector_count: usize = 0;
        var chunk_index = self.output_head;
        // A writev call sees only shard-owned slices. The first slice starts at
        // its saved partial-write offset; later slices remain untouched until the
        // kernel reports that preceding bytes were consumed.
        while (chunk_index < self.output.items.len and vector_count < vectors.len) : (chunk_index += 1) {
            const chunk = &self.output.items[chunk_index];
            var part_index: usize = chunk.part_index;
            while (part_index < chunk.part_count and vector_count < vectors.len) : (part_index += 1) {
                const offset = if (chunk_index == self.output_head and part_index == chunk.part_index) chunk.written else 0;
                const bytes = chunk.partBytes(part_index)[offset..];
                if (bytes.len == 0) continue;
                vectors[vector_count] = .{ .base = bytes.ptr, .len = bytes.len };
                vector_count += 1;
            }
        }
        return vector_count;
    }

    pub fn consumeOutput(self: *ClientSession, allocator: std.mem.Allocator, count: usize) ReleasedCredit {
        var remaining = count;
        var released: ReleasedCredit = .{};
        while (remaining > 0) {
            const chunk = self.currentOutput() orelse break;
            const consumed = chunk.consume(remaining);
            remaining -= consumed;
            if (!chunk.complete()) break;
            // Streaming credit belongs to the whole prefix/body/suffix record.
            // Returning it only here keeps the upstream paused until every byte
            // represented by that record has left downstream output.
            const credit = self.releaseCurrent(allocator);
            released.bytes += credit;
            released.chunks += @intFromBool(credit != 0);
            released.records += 1;
        }
        return released;
    }

    pub fn deinit(self: *ClientSession, allocator: std.mem.Allocator) void {
        // ArrayListUnmanaged stores only pointer/len/cap.  It does not remember an
        // allocator, which is why every operation that can allocate receives one
        // explicitly.  This keeps the struct smaller and avoids hiding allocation
        // choices in long-lived session state.
        if (self.authenticated_gateway) |gateway| gateway.deinit();
        self.authenticated_gateway = null;
        if (self.authenticated_credential_id.len > 0) allocator.free(self.authenticated_credential_id);
        self.authenticated_credential_id = &.{};
        if (self.pending_metrics) |record| record.destroy();
        self.pending_metrics = null;
        self.read_buf.deinit(allocator);
        while (self.currentOutput()) |_| _ = self.releaseCurrent(allocator);
        self.output.deinit(allocator);
    }

    pub fn consumeFrame(self: *ClientSession, frame_len: usize) void {
        // Discard the first framed request; any pipelined bytes shift to the
        // front and stay shard-owned for the next dispatch.
        const remaining_len = self.read_buf.items.len - frame_len;
        if (remaining_len > 0) {
            std.mem.copyForwards(u8, self.read_buf.items[0..remaining_len], self.read_buf.items[frame_len..]);
        }
        self.read_buf.items.len = remaining_len;
    }

    // Move a frame body into its own allocation while preserving the pipelined
    // suffix in new session storage. The returned body owns the original read
    // buffer allocation after its bytes have been shifted to offset zero.
    pub fn extractFrameBody(self: *ClientSession, frame_len: usize, body_offset: usize, retained: []u8) struct { allocation: []u8, bytes: []u8 } {
        std.debug.assert(frame_len <= self.read_buf.items.len);
        std.debug.assert(body_offset <= frame_len);
        const suffix_len = self.read_buf.items.len - frame_len;
        std.debug.assert(retained.len == suffix_len);
        if (suffix_len > 0) @memcpy(retained, self.read_buf.items[frame_len..]);
        const frame = self.read_buf.allocatedSlice();
        self.read_buf = .{ .items = &.{}, .capacity = 0 };
        if (retained.len > 0) {
            self.read_buf.items = retained;
            self.read_buf.capacity = retained.len;
        }
        std.mem.copyForwards(u8, frame[0 .. frame_len - body_offset], frame[body_offset..frame_len]);
        return .{ .allocation = frame, .bytes = frame[0 .. frame_len - body_offset] };
    }
};

pub const ReleasedCredit = struct {
    bytes: usize = 0,
    chunks: usize = 0,
    // Output records (OutputChunks) fully released; the per-turn write-record
    // budget counts these.
    records: usize = 0,

    pub fn add(self: *ReleasedCredit, other: ReleasedCredit) void {
        self.bytes += other.bytes;
        self.chunks += other.chunks;
        self.records += other.records;
    }
};

// GatewayShard half of a per-request telemetry record. All scalars; the fixed
// gateway-id copy lets the shard record gateway-local failures (saturation,
// version rejection, disconnect) even after the worker record is gone.
pub const MetricsStamps = struct {
    active: bool = false,
    t_frame_ns: u64 = 0,
    t_submit_ns: u64 = 0,
    t_head_ns: u64 = 0,
    requested_at_ms: i64 = 0,
    gateway_id: [64]u8 = [_]u8{0} ** 64,
    gateway_id_len: usize = 0,
    // Fixed copy of the authenticated API-key id, mirrored from the
    // session-scoped `authenticated_credential_id` at dispatch time.
    credential_id: [64]u8 = [_]u8{0} ** 64,
    credential_id_len: usize = 0,
    request_body_bytes: u64 = 0,
    stream_usage: records.TokenUsage = .{},
    stream_usage_present: bool = false,
    // Upstream protocol of the routed request's resolved target; selects the
    // stream-usage parser. Stamped from the transfer context when a transfer
    // starts; MCP transfers are never scanned.
    upstream_protocol: @import("kosmoy-gateway-upstream").messages.UpstreamProtocol = .openai_chat,
};

pub const OutputChunk = struct {
    const prefix_buffer_bytes = 2 * @sizeOf(usize) + 2;

    parts: [3]Part = undefined,
    part_count: u8,
    part_index: u8 = 0,
    written: usize = 0,
    // Body bytes represented by this HTTP chunk. Credit is returned only after
    // the framed bytes leave the downstream output queue.
    credit: usize = 0,
    // Inline storage for the HTTP chunk-size prefix ("<hex>\r\n"). No Part
    // stores a slice into this array: `.inline_prefix` derives the slice from the
    // chunk's current address, so ArrayList relocation is always safe.
    prefix_buf: [prefix_buffer_bytes]u8 = undefined,
    prefix_len: u8 = 0,

    pub const Part = union(enum) {
        inline_prefix,
        borrowed: []const u8,
        owned: []u8,
    };

    comptime {
        if (prefix_buffer_bytes < 2 * @sizeOf(usize) + 2) @compileError("chunk prefix buffer cannot hold usize hex plus CRLF");
        if (prefix_buffer_bytes > std.math.maxInt(u8)) @compileError("chunk prefix length does not fit in u8");
    }

    pub fn owned(bytes: []u8, credit: usize) OutputChunk {
        var chunk = OutputChunk{ .part_count = 1, .credit = credit };
        chunk.parts[0] = .{ .owned = bytes };
        return chunk;
    }

    pub fn buffered(head: []u8, body: []u8) OutputChunk {
        var chunk = OutputChunk{ .part_count = 2 };
        chunk.parts[0] = .{ .owned = head };
        chunk.parts[1] = .{ .owned = body };
        return chunk;
    }

    // Build one HTTP/1.1 chunk frame. The size prefix is formatted into the
    // chunk's inline buffer (borrowed), so only the body needs an allocation.
    pub fn framed(length: usize, body: []u8) OutputChunk {
        var chunk = OutputChunk{ .part_count = 3, .credit = body.len };
        const prefix = std.fmt.bufPrint(&chunk.prefix_buf, "{x}\r\n", .{length}) catch unreachable;
        chunk.prefix_len = @intCast(prefix.len);
        chunk.parts[0] = .inline_prefix;
        chunk.parts[1] = .{ .owned = body };
        chunk.parts[2] = .{ .borrowed = "\r\n" };
        return chunk;
    }

    fn partBytes(self: *const OutputChunk, index: usize) []const u8 {
        std.debug.assert(index < self.part_count);
        return switch (self.parts[index]) {
            .inline_prefix => self.prefix_buf[0..self.prefix_len],
            .borrowed => |bytes| bytes,
            .owned => |bytes| bytes,
        };
    }

    fn partLen(self: *const OutputChunk, index: usize) usize {
        return self.partBytes(index).len;
    }

    pub fn remainingPart(self: *const OutputChunk) []const u8 {
        return self.partBytes(self.part_index)[self.written..];
    }

    // Total bytes across every initialized part, owned or borrowed. This is the
    // memory the session retains until the whole record is released, so it is
    // the quantity charged to output budgets.
    pub fn outputBytes(self: *const OutputChunk) usize {
        var total: usize = 0;
        for (0..self.part_count) |index| total += self.partLen(index);
        return total;
    }

    pub fn consume(self: *OutputChunk, count: usize) usize {
        var remaining = count;
        while (remaining > 0 and self.part_index < self.part_count) {
            const part_len = self.partLen(self.part_index);
            const available = part_len - self.written;
            const consumed = @min(available, remaining);
            self.written += consumed;
            remaining -= consumed;
            if (self.written == part_len) {
                self.part_index += 1;
                self.written = 0;
            }
        }
        // Empty bodies are valid (notably 204 responses). Walk zero-length tail
        // parts even when the preceding write ended exactly at the response head,
        // otherwise the queue would retain a chunk with no vector to write.
        while (self.part_index < self.part_count and self.partLen(self.part_index) == 0) self.part_index += 1;
        return count - remaining;
    }

    pub fn complete(self: *const OutputChunk) bool {
        return self.part_index == self.part_count;
    }

    pub fn deinit(self: *OutputChunk, allocator: std.mem.Allocator) void {
        for (self.parts[0..self.part_count]) |part| switch (part) {
            .owned => |bytes| allocator.free(bytes),
            .inline_prefix, .borrowed => {},
        };
    }
};

test "framed output remains valid across repeated queue relocation" {
    var session = ClientSession{ .fd = -1 };
    defer session.deinit(std.testing.allocator);

    var growths: usize = 0;
    var previous_capacity: usize = session.output.capacity;
    for (0..256) |index| {
        const body = try std.fmt.allocPrint(std.testing.allocator, "body-{d}", .{index});
        try session.enqueue(std.testing.allocator, .framed(body.len, body));
        if (session.output.capacity != previous_capacity) {
            growths += 1;
            previous_capacity = session.output.capacity;
        }
    }
    try std.testing.expect(growths >= 2);

    var expected_bytes: usize = 0;
    var expected_credit: usize = 0;
    for (session.output.items, 0..) |*chunk, index| {
        const expected_body = try std.fmt.allocPrint(std.testing.allocator, "body-{d}", .{index});
        defer std.testing.allocator.free(expected_body);
        var expected_prefix: [32]u8 = undefined;
        const prefix = try std.fmt.bufPrint(&expected_prefix, "{x}\r\n", .{expected_body.len});
        try std.testing.expectEqualStrings(prefix, chunk.partBytes(0));
        try std.testing.expectEqualStrings(expected_body, chunk.partBytes(1));
        try std.testing.expectEqualStrings("\r\n", chunk.partBytes(2));
        expected_bytes += prefix.len + expected_body.len + 2;
        expected_credit += expected_body.len;
    }
    try std.testing.expectEqual(expected_bytes, session.output_bytes);

    var released_bytes: usize = 0;
    var released_chunks: usize = 0;
    while (session.currentOutput() != null) {
        const released = session.consumeOutput(std.testing.allocator, 1);
        released_bytes += released.bytes;
        released_chunks += released.chunks;
    }
    try std.testing.expectEqual(@as(usize, 256), released_chunks);
    try std.testing.expectEqual(expected_credit, released_bytes);
    try std.testing.expectEqual(@as(usize, 0), session.output_bytes);
}

test "inline prefix storage covers zero and maximum usize lengths" {
    var zero = OutputChunk.framed(0, try std.testing.allocator.alloc(u8, 0));
    defer zero.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("0\r\n", zero.partBytes(0));

    var maximum = OutputChunk.framed(std.math.maxInt(usize), try std.testing.allocator.alloc(u8, 0));
    defer maximum.deinit(std.testing.allocator);
    var expected: [OutputChunk.prefix_buffer_bytes]u8 = undefined;
    const prefix = try std.fmt.bufPrint(&expected, "{x}\r\n", .{std.math.maxInt(usize)});
    try std.testing.expectEqualStrings(prefix, maximum.partBytes(0));
}

test "extract frame body preserves a pipelined suffix" {
    var session = ClientSession{ .fd = -1 };
    defer session.deinit(std.testing.allocator);
    try session.read_buf.appendSlice(std.testing.allocator, "headfirst-bodysecond-frame");

    const suffix = try std.testing.allocator.alloc(u8, "second-frame".len);
    const body = session.extractFrameBody("headfirst-body".len, "head".len, suffix);
    defer std.testing.allocator.free(body.allocation);
    try std.testing.expectEqualStrings("first-body", body.bytes);
    try std.testing.expectEqualStrings("second-frame", session.read_buf.items);
    try std.testing.expect(body.bytes.ptr == body.allocation.ptr);
    try std.testing.expect(session.read_buf.items.ptr == suffix.ptr);

    // The retained suffix has independent ownership and remains valid after the
    // extracted storage is overwritten.
    @memset(body.bytes, 'x');
    try std.testing.expectEqualStrings("second-frame", session.read_buf.items);
}

pub const UpstreamFailureAction = enum {
    send_gateway_error,
    close_after_drain,
};

// Unmanaged for the same reason as the buffers: the owning GatewayShard supplies the
// allocator explicitly, and the table itself stays just the data structure.
pub const ClientSessionTable = std.AutoHashMapUnmanaged(types.SessionId, ClientSession);
