const std = @import("std");
const messages = @import("kosmoy-gateway-upstream").messages;
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const records = @import("kosmoy-gateway-telemetry");
const forwarding = @import("kosmoy-gateway-forwarding");

pub const command_lane_capacity = 256;
pub const completion_lane_capacity = 256;
pub const max_lane_pairs = 256;

const max_starts_per_worker = 4096;
const max_commands_per_worker = max_starts_per_worker;
pub const max_queued_start_bytes_per_worker = 64 * 1024 * 1024;
const max_events_per_shard = 8192;
const completion_headroom_slots = 1024;
pub const preparation_terminal_capacity = max_events_per_shard - completion_headroom_slots;
pub const max_completion_owned_bytes_per_shard = 64 * 1024 * 1024;

pub const Start = struct {
    context: messages.RequestContext,
    gateway: virtual_gateway.Handle,
    body: forwarding.OwnedBody,
    client_protocol: messages.ClientProtocol = .openai_chat,
    // Owned route metadata copied from the request head (MCP routing, or the
    // Anthropic passthrough headers); freed by `deinitStart` (pool teardown)
    // or by the worker's cancelled-start path. Null for OpenAI chat.
    route_meta: ?messages.RouteMeta = null,

    // Combined queue-budget bytes: the body plus the owned route metadata.
    fn routeMetaBytes(self: Start) usize {
        return if (self.route_meta) |meta| meta.ownedBytes() else 0;
    }

    pub fn queuedBytes(self: Start) usize {
        return self.body.len() + self.routeMetaBytes();
    }
};

pub const PreparedStart = struct {
    context: messages.RequestContext,
    prepared: messages.PreparedRequest,
};

pub const prepared_lane_capacity = 64;

// One lane for each preparation-worker -> owning-shard pair. Reservation
// happens before push, so a lane-full result leaves ownership with its sole
// producer and can be retained in that preparation worker's pending queue.
pub const PreparedInbox = struct {
    lanes: []SpscLane(PreparedStart) = &.{},
    cursor: usize = 0,
    stopped: std.atomic.Value(bool) = .init(false),
    producers: std.atomic.Value(usize) = .init(0),
    wake_armed: std.atomic.Value(bool) = .init(false),

    pub fn init(self: *PreparedInbox, allocator: std.mem.Allocator, preparation_workers: usize) !void {
        self.* = .{ .lanes = try allocator.alloc(SpscLane(PreparedStart), preparation_workers) };
        var initialized: usize = 0;
        errdefer {
            for (self.lanes[0..initialized]) |*lane| lane.deinit(allocator);
            allocator.free(self.lanes);
            self.* = .{};
        }
        for (self.lanes) |*lane| {
            lane.* = .{};
            try lane.init(allocator, prepared_lane_capacity);
            initialized += 1;
        }
    }

    pub fn push(self: *PreparedInbox, preparation_worker_id: usize, start: PreparedStart) !bool {
        if (self.stopped.load(.acquire)) return error.SchedulerStopped;
        if (preparation_worker_id >= self.lanes.len) return error.InvalidWorker;
        _ = self.producers.fetchAdd(1, .acquire);
        defer _ = self.producers.fetchSub(1, .release);
        if (self.stopped.load(.acquire)) return error.SchedulerStopped;
        if (!self.lanes[preparation_worker_id].push(start)) return error.InboxFull;
        return !self.wake_armed.swap(true, .acq_rel);
    }

    pub fn pop(self: *PreparedInbox) ?PreparedStart {
        if (self.lanes.len == 0) return null;
        for (0..self.lanes.len) |offset| {
            const index = (self.cursor + offset) % self.lanes.len;
            if (self.lanes[index].pop()) |start| {
                self.cursor = (index + 1) % self.lanes.len;
                return start;
            }
        }
        return null;
    }

    pub fn clearWakeAndRescan(self: *PreparedInbox) bool {
        self.wake_armed.store(false, .release);
        if (!self.hasItems()) return false;
        return !self.wake_armed.swap(true, .acq_rel);
    }

    pub fn hasItems(self: *const PreparedInbox) bool {
        for (self.lanes) |*lane| if (lane.hasItems()) return true;
        return false;
    }

    pub fn stop(self: *PreparedInbox) bool {
        if (self.stopped.swap(true, .acq_rel)) return false;
        while (self.producers.load(.acquire) != 0) std.atomic.spinLoopHint();
        return true;
    }

    pub fn isStopped(self: *const PreparedInbox) bool {
        return self.stopped.load(.acquire);
    }

    pub fn deinit(self: *PreparedInbox, allocator: std.mem.Allocator) void {
        for (self.lanes) |*lane| {
            while (lane.pop()) |start| start.prepared.deinit(allocator);
            lane.deinit(allocator);
        }
        if (self.lanes.len > 0) allocator.free(self.lanes);
        self.* = .{};
    }
};

pub const Command = union(enum) { start: Start };

pub const CompletionResult = union(enum) {
    response: []u8,
    err: anyerror,
};

pub const Completion = struct {
    context: messages.RequestContext,
    result: CompletionResult,
    metrics: ?*records.RequestMetrics = null,

    pub fn freeOwned(self: Completion, allocator: std.mem.Allocator) void {
        freeResult(allocator, self.result);
        if (self.metrics) |metrics| metrics.destroy();
    }
};

const Reservation = struct {
    value: std.atomic.Value(usize) = .init(0),

    fn acquire(self: *Reservation, amount: usize, limit: usize) bool {
        var current = self.value.load(.monotonic);
        while (amount <= limit -| current) {
            if (self.value.cmpxchgWeak(current, current + amount, .acq_rel, .monotonic)) |observed| {
                current = observed;
            } else return true;
        }
        return false;
    }

    fn release(self: *Reservation, amount: usize) void {
        const previous = self.value.fetchSub(amount, .acq_rel);
        std.debug.assert(previous >= amount);
    }

    fn load(self: *const Reservation) usize {
        return self.value.load(.acquire);
    }
};

pub fn SpscLane(comptime T: type) type {
    return struct {
        slots: []T = &.{},
        // Producer and consumer write distinct cache lines. Padding is explicit
        // because these indices are the only contended lane metadata.
        write_index: std.atomic.Value(usize) align(64) = .init(0),
        write_padding: [64 - @sizeOf(std.atomic.Value(usize))]u8 = undefined,
        read_index: std.atomic.Value(usize) align(64) = .init(0),
        read_padding: [64 - @sizeOf(std.atomic.Value(usize))]u8 = undefined,

        const Self = @This();

        pub fn init(self: *Self, allocator: std.mem.Allocator, capacity: usize) !void {
            self.* = .{ .slots = try allocator.alloc(T, capacity) };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            if (self.slots.len > 0) allocator.free(self.slots);
            self.* = .{};
        }

        pub fn push(self: *Self, item: T) bool {
            const write = self.write_index.load(.monotonic);
            const read = self.read_index.load(.acquire);
            if (write -% read >= self.slots.len) return false;
            self.slots[write % self.slots.len] = item;
            self.write_index.store(write +% 1, .release);
            return true;
        }

        pub fn pop(self: *Self) ?T {
            const read = self.read_index.load(.monotonic);
            const write = self.write_index.load(.acquire);
            if (read == write) return null;
            const item = self.slots[read % self.slots.len];
            self.read_index.store(read +% 1, .release);
            return item;
        }

        pub fn hasItems(self: *const Self) bool {
            return self.read_index.load(.acquire) != self.write_index.load(.acquire);
        }
    };
}

const CommandLane = struct {
    starts: SpscLane(Start) = .{},

    fn init(self: *CommandLane, allocator: std.mem.Allocator) !void {
        try self.starts.init(allocator, command_lane_capacity);
    }

    fn deinit(self: *CommandLane, allocator: std.mem.Allocator) void {
        self.starts.deinit(allocator);
    }

    fn hasItems(self: *const CommandLane) bool {
        return self.starts.hasItems();
    }
};

pub const Inbox = struct {
    lanes: []CommandLane = &.{},
    commands: Reservation = .{},
    starts: Reservation = .{},
    start_bytes: Reservation = .{},
    stopped: std.atomic.Value(bool) = .init(false),
    producers: std.atomic.Value(usize) = .init(0),
    wake_armed: std.atomic.Value(bool) = .init(false),
    start_cursor: usize = 0,

    pub fn init(self: *Inbox, allocator: std.mem.Allocator, shard_count: usize) !void {
        self.* = .{ .lanes = try allocator.alloc(CommandLane, shard_count) };
        var initialized: usize = 0;
        errdefer {
            for (self.lanes[0..initialized]) |*lane| lane.deinit(allocator);
            allocator.free(self.lanes);
            self.* = .{};
        }
        for (self.lanes) |*lane| {
            lane.* = .{};
            try lane.init(allocator);
            initialized += 1;
        }
    }

    fn enterProducer(self: *Inbox) !void {
        if (self.stopped.load(.acquire)) return error.SchedulerStopped;
        _ = self.producers.fetchAdd(1, .acquire);
        if (self.stopped.load(.acquire)) {
            _ = self.producers.fetchSub(1, .release);
            return error.SchedulerStopped;
        }
    }

    fn leaveProducer(self: *Inbox) void {
        _ = self.producers.fetchSub(1, .release);
    }

    pub fn push(self: *Inbox, shard_id: usize, command: Command) !bool {
        if (shard_id >= self.lanes.len) return error.InvalidShard;
        const lane = &self.lanes[shard_id];
        try self.enterProducer();
        defer self.leaveProducer();
        switch (command) {
            .start => |start| {
                if (!self.commands.acquire(1, max_commands_per_worker)) return error.InboxFull;
                errdefer self.commands.release(1);
                if (!self.starts.acquire(1, max_starts_per_worker)) return error.InboxFull;
                errdefer self.starts.release(1);
                if (!self.start_bytes.acquire(start.queuedBytes(), max_queued_start_bytes_per_worker)) return error.InboxFull;
                errdefer self.start_bytes.release(start.queuedBytes());
                if (!lane.starts.push(start)) return error.InboxFull;
            },
        }
        return !self.wake_armed.swap(true, .acq_rel);
    }

    pub fn drainBatch(self: *Inbox, batch: []Command, max_starts: usize, max_start_bytes: usize) usize {
        var count: usize = 0;
        var starts_taken: usize = 0;
        var bytes_taken: usize = 0;
        while (count < batch.len and starts_taken < max_starts) {
            const lane_index = self.nextLaneWithStart() orelse break;
            const start = self.lanes[lane_index].starts.pop().?;
            self.commands.release(1);
            self.starts.release(1);
            self.start_bytes.release(start.queuedBytes());
            batch[count] = .{ .start = start };
            count += 1;
            starts_taken += 1;
            bytes_taken += start.queuedBytes();
            // Include the crossing record so one admitted large request cannot
            // be stranded forever at the front of its lane.
            if (bytes_taken >= max_start_bytes) break;
        }
        return count;
    }

    fn nextLaneWithStart(self: *Inbox) ?usize {
        if (self.lanes.len == 0) return null;
        for (0..self.lanes.len) |offset| {
            const index = (self.start_cursor + offset) % self.lanes.len;
            if (self.lanes[index].starts.hasItems()) {
                self.start_cursor = (index + 1) % self.lanes.len;
                return index;
            }
        }
        return null;
    }

    pub fn depth(self: *const Inbox) usize {
        return self.commands.load();
    }

    pub fn queuedStartBytes(self: *const Inbox) usize {
        return self.start_bytes.load();
    }

    pub fn isStopped(self: *const Inbox) bool {
        return self.stopped.load(.acquire);
    }

    pub fn clearWakeAndRescan(self: *Inbox) bool {
        self.wake_armed.store(false, .release);
        if (!self.hasItems()) return false;
        return !self.wake_armed.swap(true, .acq_rel);
    }

    fn hasItems(self: *const Inbox) bool {
        for (self.lanes) |*lane| if (lane.hasItems()) return true;
        return false;
    }

    pub fn stop(self: *Inbox) bool {
        if (self.stopped.swap(true, .acq_rel)) return false;
        while (self.producers.load(.acquire) != 0) std.atomic.spinLoopHint();
        return true;
    }

    pub fn drainedAndStopped(self: *const Inbox) bool {
        return self.stopped.load(.acquire) and self.depth() == 0;
    }

    pub fn deinit(self: *Inbox, allocator: std.mem.Allocator) void {
        for (self.lanes) |*lane| {
            while (lane.starts.pop()) |start| deinitStart(allocator, start);
            lane.deinit(allocator);
        }
        if (self.lanes.len > 0) allocator.free(self.lanes);
        self.* = .{};
    }
};

const CompletionLane = SpscLane(Completion);

pub const CompletionQueue = struct {
    lanes: []CompletionLane = &.{},
    entries: Reservation = .{},
    owned_bytes: Reservation = .{},
    wake_armed: std.atomic.Value(bool) = .init(false),
    cursor: usize = 0,

    pub fn init(self: *CompletionQueue, allocator: std.mem.Allocator, worker_count: usize) !void {
        self.* = .{ .lanes = try allocator.alloc(CompletionLane, worker_count) };
        var initialized: usize = 0;
        errdefer {
            for (self.lanes[0..initialized]) |*lane| lane.deinit(allocator);
            allocator.free(self.lanes);
            self.* = .{};
        }
        for (self.lanes) |*lane| {
            lane.* = .{};
            try lane.init(allocator, completion_lane_capacity);
            initialized += 1;
        }
    }

    pub fn push(self: *CompletionQueue, preparer_id: usize, completion: Completion) !bool {
        if (preparer_id >= self.lanes.len) return error.InvalidWorker;
        if (!self.entries.acquire(1, max_events_per_shard)) return error.CompletionQueueFull;
        errdefer self.entries.release(1);

        const bytes = completionOwnedBytes(completion);
        if (!self.owned_bytes.acquire(bytes, max_completion_owned_bytes_per_shard)) return error.CompletionByteBudgetExceeded;
        errdefer self.owned_bytes.release(bytes);
        if (!self.lanes[preparer_id].push(completion)) return error.CompletionQueueFull;
        return !self.wake_armed.swap(true, .acq_rel);
    }

    pub fn drainBatch(self: *CompletionQueue, batch: []Completion, source_workers: []u16, byte_budget: usize) usize {
        std.debug.assert(batch.len == source_workers.len);
        var count: usize = 0;
        var moved_bytes: usize = 0;
        while (count < batch.len) {
            const source = self.nextLane() orelse break;
            const completion = self.lanes[source].pop().?;
            const bytes = completionOwnedBytes(completion);
            self.entries.release(1);
            self.owned_bytes.release(bytes);
            batch[count] = completion;
            source_workers[count] = @intCast(source);
            count += 1;
            moved_bytes += bytes;
            // Include the record which crosses the fairness byte budget.
            if (moved_bytes >= byte_budget) break;
        }
        return count;
    }

    pub fn pop(self: *CompletionQueue) ?Completion {
        var batch: [1]Completion = undefined;
        var sources: [1]u16 = undefined;
        if (self.drainBatch(&batch, &sources, std.math.maxInt(usize)) != 1) return null;
        if (self.isEmpty()) self.wake_armed.store(false, .release);
        return batch[0];
    }

    fn nextLane(self: *CompletionQueue) ?usize {
        if (self.lanes.len == 0) return null;
        for (0..self.lanes.len) |offset| {
            const index = (self.cursor + offset) % self.lanes.len;
            if (self.lanes[index].hasItems()) {
                self.cursor = (index + 1) % self.lanes.len;
                return index;
            }
        }
        return null;
    }

    pub fn clearWakeAndRescan(self: *CompletionQueue) bool {
        self.wake_armed.store(false, .release);
        if (self.isEmpty()) return false;
        return !self.wake_armed.swap(true, .acq_rel);
    }

    pub fn isEmpty(self: *const CompletionQueue) bool {
        for (self.lanes) |*lane| if (lane.hasItems()) return false;
        return true;
    }

    pub fn deinit(self: *CompletionQueue, allocator: std.mem.Allocator) void {
        for (self.lanes) |*lane| {
            while (lane.pop()) |completion| completion.freeOwned(allocator);
            lane.deinit(allocator);
        }
        if (self.lanes.len > 0) allocator.free(self.lanes);
        self.* = .{};
    }
};

pub fn freeResult(allocator: std.mem.Allocator, result: CompletionResult) void {
    switch (result) {
        .response => |response| allocator.free(response),
        .err => {},
    }
}

pub fn completionOwnedBytes(completion: Completion) usize {
    const payload = switch (completion.result) {
        .response => |response| response.len,
        .err => 0,
    };
    return payload + if (completion.metrics) |metrics| metrics.ownedBytes() else 0;
}

pub fn deinitStart(allocator: std.mem.Allocator, start: Start) void {
    // Start owns all three values until preparation consumes or terminalizes it.
    start.gateway.deinit();
    // The value is terminally consumed here; no queue slot retains a body
    // after this function returns.
    start.body.deinit(allocator);
    if (start.route_meta) |meta| meta.deinit(allocator);
}

test "deinitStart releases the complete owned start payload" {
    const gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "owned", "Owned");
    const body = try std.testing.allocator.dupe(u8, "request body");
    const meta = try messages.McpRouteMeta.init(std.testing.allocator, "server", .{ .accept = "application/json", .content_type = "application/json", .session_id = "session" });
    deinitStart(std.testing.allocator, .{
        .context = testContext(1, 0, 0),
        .gateway = .{ .gateway = gateway },
        .body = .fromAllocation(body),
        .route_meta = .{ .mcp = meta },
    });
}

fn emptyGatewayHandle() !virtual_gateway.Handle {
    return .{ .gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "gateway", "Gateway") };
}

fn testContext(request_id: u64, preparer_id: u16, shard_id: u16) messages.RequestContext {
    return .{ .token = .{ .request_id = request_id, .preparer_id = preparer_id }, .shard_id = shard_id, .session_id = request_id, .keep_alive = false };
}

test "spsc lane wraps and preserves full empty transitions" {
    var lane: SpscLane(u64) = .{};
    try lane.init(std.testing.allocator, 4);
    defer lane.deinit(std.testing.allocator);
    for (0..4) |value| try std.testing.expect(lane.push(value));
    try std.testing.expect(!lane.push(4));
    try std.testing.expectEqual(@as(u64, 0), lane.pop().?);
    try std.testing.expectEqual(@as(u64, 1), lane.pop().?);
    try std.testing.expect(lane.push(4));
    try std.testing.expect(lane.push(5));
    for (2..6) |value| try std.testing.expectEqual(@as(u64, @intCast(value)), lane.pop().?);
    try std.testing.expect(lane.pop() == null);
}

test "completion lanes reserve aggregate bytes and clean metrics" {
    var queue: CompletionQueue = .{};
    try queue.init(std.testing.allocator, 2);
    defer queue.deinit(std.testing.allocator);
    const response = try std.testing.allocator.alloc(u8, max_completion_owned_bytes_per_shard);
    _ = try queue.push(0, .{ .context = testContext(1, 0, 0), .result = .{ .response = response } });
    const rejected = try std.testing.allocator.dupe(u8, "x");
    const metrics = try records.RequestMetrics.create(std.testing.allocator, 2, "metrics-context");
    const completion = Completion{ .context = testContext(2, 1, 0), .result = .{ .response = rejected }, .metrics = metrics };
    try std.testing.expectError(error.CompletionByteBudgetExceeded, queue.push(1, completion));
    // Rejection leaves the complete descriptor, including metrics, with the
    // producer. Reading and freeing it here catches premature destruction.
    try std.testing.expectEqual(@as(u64, 2), completion.metrics.?.request_id);
    completion.freeOwned(std.testing.allocator);
}

test "spsc lane publishes concurrently without loss or reordering" {
    const item_count = 100_000;
    var lane: SpscLane(u64) = .{};
    try lane.init(std.testing.allocator, 64);
    defer lane.deinit(std.testing.allocator);

    const Producer = struct {
        fn run(target: *SpscLane(u64)) void {
            for (0..item_count) |value| {
                while (!target.push(@intCast(value))) std.atomic.spinLoopHint();
            }
        }
    };
    const producer = try std.Thread.spawn(.{}, Producer.run, .{&lane});
    for (0..item_count) |expected| {
        const item = while (true) {
            if (lane.pop()) |value| break value;
            std.atomic.spinLoopHint();
        };
        try std.testing.expectEqual(@as(u64, @intCast(expected)), item);
    }
    producer.join();
    try std.testing.expect(lane.pop() == null);
}

test "completion drain crosses byte fairness record and rotates lanes" {
    var queue: CompletionQueue = .{};
    try queue.init(std.testing.allocator, 2);
    defer queue.deinit(std.testing.allocator);
    _ = try queue.push(0, .{ .context = testContext(1, 0, 0), .result = .{ .response = try std.testing.allocator.dupe(u8, "aa") } });
    _ = try queue.push(1, .{ .context = testContext(2, 1, 0), .result = .{ .response = try std.testing.allocator.dupe(u8, "bb") } });
    var batch: [2]Completion = undefined;
    var sources: [2]u16 = undefined;
    const count = queue.drainBatch(&batch, &sources, 1);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(u16, 0), sources[0]);
    batch[0].freeOwned(std.testing.allocator);
    try std.testing.expect(!queue.isEmpty());
}

test "completion wake clear rescans concurrent authority" {
    var queue: CompletionQueue = .{};
    try queue.init(std.testing.allocator, 1);
    defer queue.deinit(std.testing.allocator);
    try std.testing.expect(try queue.push(0, .{ .context = testContext(1, 0, 0), .result = .{ .err = error.TestCompletion } }));
    try std.testing.expect(queue.clearWakeAndRescan());
}

test "completion wake clear and producer publication cannot lose work" {
    const turns = 20_000;
    var queue: CompletionQueue = .{};
    try queue.init(std.testing.allocator, 1);
    defer queue.deinit(std.testing.allocator);
    var consumed: std.atomic.Value(usize) = .init(0);

    const Producer = struct {
        fn run(target: *CompletionQueue) void {
            for (0..turns) |index| {
                const completion = Completion{ .context = testContext(@intCast(index + 1), 0, 0), .result = .{ .err = error.TestCompletion } };
                while (true) {
                    _ = target.push(0, completion) catch {
                        std.atomic.spinLoopHint();
                        continue;
                    };
                    break;
                }
            }
        }
    };
    const Consumer = struct {
        fn run(target: *CompletionQueue, count: *std.atomic.Value(usize)) void {
            while (count.load(.acquire) < turns) {
                while (target.pop()) |completion| {
                    completion.freeOwned(std.testing.allocator);
                    _ = count.fetchAdd(1, .release);
                }
                _ = target.clearWakeAndRescan();
            }
        }
    };
    const producer = try std.Thread.spawn(.{}, Producer.run, .{&queue});
    const consumer = try std.Thread.spawn(.{}, Consumer.run, .{ &queue, &consumed });
    producer.join();
    consumer.join();
    try std.testing.expectEqual(turns, consumed.load(.acquire));
    try std.testing.expect(queue.isEmpty());
}
