const std = @import("std");
const linux = std.os.linux;
const sys = @import("kosmoy-gateway-platform").linux;
const records = @import("records.zig");

// Bounded staging for per-request metrics records.
//
// Shards hand completed `RequestMetrics` records to `MetricsEngine.submit`. The
// engine holds them in one startup-preallocated bounded SPSC lane per producer
// (each shard and each preparation worker), with an eventfd doorbell and byte
// accounting, and the background publisher drains batches to the backend's
// usage-events endpoint. Bounds mirror the existing `Inbox`/`CompletionQueue` pattern: an
// overflow drops the record and increments a counter rather than blocking,
// failing, or slowing a request.
//
// The shared mutex inbox and its dynamically-growing ring are
// gone. Each producer owns exactly one lane handle and uses try-push only —
// never a mutex, never growth. The flusher drains all lanes fair round-robin.
// The aggregate record/byte ceilings are preserved and divided deterministically
// across the configured producers with a minimum lane; the topology is rejected
// when the per-lane minimum cannot fit within the aggregate.

pub const max_metrics_records = 65536;
pub const max_metrics_bytes = 64 * 1024 * 1024;
// The publisher also waits at most this long so a low-traffic stream is sent
// within a bounded window. It is an idle kick, not a reconciliation job.
pub const flush_idle_kick_ns = 250 * std.time.ns_per_ms;

// Minimum per-lane capacity so a single producer is never starved to a
// degenerate lane when the topology is large.
pub const min_lane_records = 1024;
pub const min_lane_bytes = 1024 * 1024;

pub const MetricsEngine = struct {
    allocator: std.mem.Allocator,
    enabled: bool = false,
    event_fd: sys.Fd = -1,
    // One startup-preallocated bounded lane per producer (shard + worker).
    lanes: []MetricsLane = &.{},
    // Round-robin cursor the flusher uses to drain lanes fairly.
    drain_cursor: std.atomic.Value(usize) = .init(0),

    // Counters. Each counts one documented unit.
    // Records destroyed because metrics is disabled.
    records_rejected_disabled: std.atomic.Value(u64) = .init(0),
    // Records dropped because their lane was full (record or byte capacity).
    records_dropped_capacity: std.atomic.Value(u64) = .init(0),
    // Retry attempts after a failed publication attempt.
    flush_retry_attempts: std.atomic.Value(u64) = .init(0),
    // Batches dropped after the flusher's consecutive-failure budget.
    batches_dropped_retry_exhausted: std.atomic.Value(u64) = .init(0),
    // Records in batches dropped after the retry budget.
    records_dropped_retry_exhausted: std.atomic.Value(u64) = .init(0),
    // Batches the control plane refused with a non-retryable 4xx status; they
    // are dropped at once because resending the same batch cannot succeed.
    batches_rejected: std.atomic.Value(u64) = .init(0),
    // Records in those refused batches.
    records_rejected: std.atomic.Value(u64) = .init(0),
    // Failed publication attempts (each batch POST the control plane did not
    // accept with 202).
    flush_transactions_failed: std.atomic.Value(u64) = .init(0),
    // Records destroyed during the final shutdown flush (bounded attempt).
    final_flush_dropped_records: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: std.mem.Allocator, shard_count: usize, worker_count: usize) !MetricsEngine {
        const producer_count = std.math.add(usize, shard_count, worker_count) catch return error.InvalidTopology;
        if (producer_count == 0) return error.InvalidTopology;
        // Deterministic per-lane shares of the aggregate ceilings, with a
        // minimum lane. Reject the topology when the minimum cannot fit.
        const lane_records = @max(max_metrics_records / producer_count, min_lane_records);
        const lane_bytes = @max(max_metrics_bytes / producer_count, min_lane_bytes);
        const total_records = std.math.mul(usize, lane_records, producer_count) catch return error.InvalidTopology;
        const total_bytes = std.math.mul(usize, lane_bytes, producer_count) catch return error.InvalidTopology;
        if (total_records > max_metrics_records) return error.InvalidTopology;
        if (total_bytes > max_metrics_bytes) return error.InvalidTopology;

        var engine = MetricsEngine{ .allocator = allocator };
        errdefer engine.deinit();
        engine.lanes = try allocator.alloc(MetricsLane, producer_count);
        var initialized: usize = 0;
        errdefer {
            for (engine.lanes[0..initialized]) |*lane| lane.deinit(allocator);
            allocator.free(engine.lanes);
            engine.lanes = &.{};
        }
        for (engine.lanes) |*lane| {
            lane.* = .{};
            try lane.init(allocator, lane_records, lane_bytes);
            initialized += 1;
        }
        return engine;
    }

    // Start accepting records. Creates the doorbell the flusher polls.
    pub fn start(self: *MetricsEngine) !void {
        if (self.event_fd >= 0) return error.AlreadyStarted;
        self.event_fd = try sys.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        self.enabled = true;
    }

    // The lane index for a shard producer (shards own lanes [0, shard_count)).
    pub fn laneForShard(self: *const MetricsEngine, shard_id: usize) usize {
        _ = self;
        return shard_id;
    }

    // The lane index for a preparation worker (workers own lanes
    // [shard_count, shard_count + worker_count)).
    pub fn laneForWorker(self: *const MetricsEngine, shard_count: usize, worker_id: usize) usize {
        _ = self;
        return shard_count + worker_id;
    }

    // Submit one completed record to the producer's lane. Consumes `record` on
    // every path: the lane owns it on success, otherwise it is destroyed here
    // and the drop is counted. Never blocks and never propagates an error to the
    // request path.
    pub fn submit(self: *MetricsEngine, lane_index: usize, record: *records.RequestMetrics) void {
        if (!self.enabled) {
            record.destroy();
            _ = self.records_rejected_disabled.fetchAdd(1, .monotonic);
            return;
        }
        if (lane_index >= self.lanes.len) {
            record.destroy();
            _ = self.records_dropped_capacity.fetchAdd(1, .monotonic);
            return;
        }
        const needs_wake = self.lanes[lane_index].tryPush(record);
        if (!needs_wake) {
            record.destroy();
            _ = self.records_dropped_capacity.fetchAdd(1, .monotonic);
            return;
        }
        sys.wake(self.event_fd);
    }

    // Drain a batch for the flusher, fair round-robin across lanes. Returns the
    // number of records moved out; the caller owns every returned record.
    pub fn drain(self: *MetricsEngine, batch: []*records.RequestMetrics) usize {
        var count: usize = 0;
        for (0..self.lanes.len) |_| {
            if (count >= batch.len) break;
            const lane_index = self.drain_cursor.fetchAdd(1, .acq_rel) % self.lanes.len;
            const lane = &self.lanes[lane_index];
            if (!lane.tryBeginDrain()) continue;
            while (count < batch.len) {
                const record = lane.pop() orelse break;
                batch[count] = record;
                count += 1;
            }
            lane.endDrain();
        }
        return count;
    }

    pub fn pendingCount(self: *const MetricsEngine) usize {
        var total: usize = 0;
        for (self.lanes) |*lane| total += lane.pending.load(.acquire);
        return total;
    }

    pub fn pendingBytes(self: *const MetricsEngine) usize {
        var total: usize = 0;
        for (self.lanes) |*lane| total += lane.owned_bytes.load(.acquire);
        return total;
    }

    // Startup-preallocated lane storage (the ring capacity), reported separately
    // from per-record retained bytes.
    pub fn startupLaneBytes(self: *const MetricsEngine) usize {
        var total: usize = 0;
        for (self.lanes) |*lane| total += lane.capacity * @sizeOf(*records.RequestMetrics);
        return total;
    }

    // Age in monotonic nanoseconds of the oldest record still queued across all
    // lanes; 0 when nothing is queued.
    pub fn oldestQueuedAge(self: *const MetricsEngine) u64 {
        var oldest: u64 = std.math.maxInt(u64);
        var found = false;
        for (self.lanes) |*lane| {
            const t = lane.oldest_submit_ns.load(.acquire);
            if (t != 0) {
                oldest = @min(oldest, t);
                found = true;
            }
        }
        if (!found) return 0;
        return sys.monotonicNs() -| oldest;
    }

    pub fn recordsRejectedDisabled(self: *const MetricsEngine) u64 {
        return self.records_rejected_disabled.load(.acquire);
    }

    pub fn recordsDroppedCapacity(self: *const MetricsEngine) u64 {
        return self.records_dropped_capacity.load(.acquire);
    }

    pub fn flushRetryAttempts(self: *const MetricsEngine) u64 {
        return self.flush_retry_attempts.load(.acquire);
    }

    pub fn batchesDroppedRetryExhausted(self: *const MetricsEngine) u64 {
        return self.batches_dropped_retry_exhausted.load(.acquire);
    }

    pub fn recordsDroppedRetryExhausted(self: *const MetricsEngine) u64 {
        return self.records_dropped_retry_exhausted.load(.acquire);
    }

    pub fn batchesRejected(self: *const MetricsEngine) u64 {
        return self.batches_rejected.load(.acquire);
    }

    pub fn recordsRejected(self: *const MetricsEngine) u64 {
        return self.records_rejected.load(.acquire);
    }

    pub fn flushTransactionsFailed(self: *const MetricsEngine) u64 {
        return self.flush_transactions_failed.load(.acquire);
    }

    pub fn finalFlushDroppedRecords(self: *const MetricsEngine) u64 {
        return self.final_flush_dropped_records.load(.acquire);
    }

    // Stop ingestion and free everything still staged. Callers must have joined
    // the flusher first so no drain races this teardown.
    pub fn deinit(self: *MetricsEngine) void {
        self.enabled = false;
        for (self.lanes) |*lane| lane.deinit(self.allocator);
        if (self.lanes.len > 0) self.allocator.free(self.lanes);
        self.lanes = &.{};
        if (self.event_fd >= 0) {
            sys.close(self.event_fd);
            self.event_fd = -1;
        }
    }
};

// One startup-preallocated bounded SPSC lane. Exactly one producer (the owning
// shard or worker) pushes; the flusher is the consumer. The `draining` flag is a
// consumer-side try-lock so multiple flusher threads never pop the same lane
// concurrently. The producer never waits and never grows.
pub const MetricsLane = struct {
    slots: []*records.RequestMetrics = &.{},
    // Producer and consumer write distinct cache lines. Padding is explicit
    // because these indices are the only contended lane metadata.
    write_index: std.atomic.Value(usize) align(64) = .init(0),
    write_padding: [64 - @sizeOf(std.atomic.Value(usize))]u8 = undefined,
    read_index: std.atomic.Value(usize) align(64) = .init(0),
    read_padding: [64 - @sizeOf(std.atomic.Value(usize))]u8 = undefined,
    // Consumer-side try-lock: only one flusher thread drains this lane at a time.
    draining: std.atomic.Value(bool) = .init(false),
    owned_bytes: std.atomic.Value(usize) = .init(0),
    pending: std.atomic.Value(usize) = .init(0),
    // Monotonic submission time of the oldest record in this lane (0 when empty).
    oldest_submit_ns: std.atomic.Value(u64) = .init(0),
    capacity: usize = 0,
    byte_capacity: usize = 0,

    pub fn init(self: *MetricsLane, allocator: std.mem.Allocator, capacity: usize, byte_capacity: usize) !void {
        self.* = .{
            .slots = try allocator.alloc(*records.RequestMetrics, capacity),
            .capacity = capacity,
            .byte_capacity = byte_capacity,
        };
    }

    pub fn deinit(self: *MetricsLane, allocator: std.mem.Allocator) void {
        while (self.pop()) |record| record.destroy();
        if (self.slots.len > 0) allocator.free(self.slots);
        self.* = .{};
    }

    // Producer try-push. Returns true when the record was accepted (and the
    // caller must wake the doorbell); false when the lane is full and the caller
    // destroys the record. Never blocks, never allocates, never grows.
    pub fn tryPush(self: *MetricsLane, record: *records.RequestMetrics) bool {
        const write = self.write_index.load(.monotonic);
        const read = self.read_index.load(.acquire);
        if (write -% read >= self.capacity) return false;
        const bytes = record.retainedBytes();
        if (bytes > self.byte_capacity -| self.owned_bytes.load(.acquire)) return false;
        self.slots[write % self.capacity] = record;
        _ = self.owned_bytes.fetchAdd(bytes, .release);
        if (self.pending.fetchAdd(1, .release) == 0) {
            self.oldest_submit_ns.store(sys.monotonicNs(), .release);
        }
        // Publish the slot only after all accounting is visible. The consumer
        // may pop immediately after observing this release-store.
        self.write_index.store(write +% 1, .release);
        return true;
    }

    // Consumer pop. The caller must hold the drain try-lock.
    pub fn pop(self: *MetricsLane) ?*records.RequestMetrics {
        const read = self.read_index.load(.monotonic);
        const write = self.write_index.load(.acquire);
        if (read == write) return null;
        const record = self.slots[read % self.capacity];
        self.read_index.store(read +% 1, .release);
        _ = self.owned_bytes.fetchSub(record.retainedBytes(), .release);
        if (self.pending.fetchSub(1, .release) == 1) {
            self.oldest_submit_ns.store(0, .release);
        }
        return record;
    }

    pub fn tryBeginDrain(self: *MetricsLane) bool {
        return !self.draining.swap(true, .acq_rel);
    }

    pub fn endDrain(self: *MetricsLane) void {
        self.draining.store(false, .release);
    }

    pub fn hasItems(self: *const MetricsLane) bool {
        return self.read_index.load(.acquire) != self.write_index.load(.acquire);
    }
};

test "metrics lanes bound records and byte accounting" {
    var engine = try MetricsEngine.init(std.testing.allocator, 1, 0);
    defer engine.deinit();
    try engine.start();

    const lane = engine.laneForShard(0);
    for (0..3) |index| {
        const record = try records.RequestMetrics.create(std.testing.allocator, index, "g");
        if (index == 1) record.setCredentialId("a-long-credential-id");
        engine.submit(lane, record);
    }
    try std.testing.expectEqual(@as(usize, 3), engine.pendingCount());
    try std.testing.expect(engine.pendingBytes() > 0);

    var batch: [8]*records.RequestMetrics = undefined;
    const count = engine.drain(&batch);
    try std.testing.expectEqual(@as(usize, 3), count);
    for (batch[0..count]) |record| record.destroy();
    try std.testing.expectEqual(@as(usize, 0), engine.pendingCount());
    try std.testing.expectEqual(@as(usize, 0), engine.pendingBytes());
}

test "metrics engine drops records when disabled and on capacity" {
    var engine = try MetricsEngine.init(std.testing.allocator, 1, 0);
    defer engine.deinit();

    const disabled_record = try records.RequestMetrics.create(std.testing.allocator, 1, "g");
    engine.submit(engine.laneForShard(0), disabled_record);
    try std.testing.expectEqual(@as(usize, 0), engine.pendingCount());
    try std.testing.expectEqual(@as(u64, 1), engine.recordsRejectedDisabled());

    try engine.start();
    // Fill the lane to its record bound, then confirm the next submit drops.
    const lane = engine.laneForShard(0);
    while (engine.lanes[lane].pending.load(.acquire) < engine.lanes[lane].capacity) {
        engine.submit(lane, try records.RequestMetrics.create(std.testing.allocator, @intCast(engine.lanes[lane].pending.load(.acquire)), "g"));
    }
    const overflow = try records.RequestMetrics.create(std.testing.allocator, max_metrics_records, "g");
    engine.submit(lane, overflow);
    try std.testing.expectEqual(@as(u64, 1), engine.recordsDroppedCapacity());
    try std.testing.expectEqual(@as(u64, 1), engine.recordsRejectedDisabled());
}

test "metrics lane topology divides capacity with a minimum lane" {
    // A large topology still gives every producer a minimum lane.
    var engine = try MetricsEngine.init(std.testing.allocator, 8, 8);
    defer engine.deinit();
    try std.testing.expectEqual(@as(usize, 16), engine.lanes.len);
    for (engine.lanes) |*lane| {
        try std.testing.expect(lane.capacity >= min_lane_records);
        try std.testing.expect(lane.byte_capacity >= min_lane_bytes);
    }
    // Aggregate ceilings are preserved.
    var total_records: usize = 0;
    var total_bytes: usize = 0;
    for (engine.lanes) |*lane| {
        total_records += lane.capacity;
        total_bytes += lane.byte_capacity;
    }
    try std.testing.expect(total_records >= max_metrics_records);
    try std.testing.expect(total_bytes >= max_metrics_bytes);
}

test "metrics lane round robin drains fairly across producers" {
    var engine = try MetricsEngine.init(std.testing.allocator, 2, 0);
    defer engine.deinit();
    try engine.start();
    // Push one record to each shard lane.
    for (0..2) |shard| {
        engine.submit(engine.laneForShard(shard), try records.RequestMetrics.create(std.testing.allocator, shard, "g"));
    }
    var batch: [8]*records.RequestMetrics = undefined;
    const count = engine.drain(&batch);
    try std.testing.expectEqual(@as(usize, 2), count);
    for (batch[0..count]) |r| r.destroy();
    try std.testing.expectEqual(@as(usize, 0), engine.pendingCount());
}
