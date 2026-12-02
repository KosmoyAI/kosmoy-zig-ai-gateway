const std = @import("std");

pub const max_model_remotes = 16;
pub const max_total_model_remotes = 4096 * max_model_remotes;
// Cooldown before the recovery probe of an unusable remote: always after it
// became unreachable, and after quota exhaustion unless the evaluator
// configures its own interval (quota fallback's `probe_after_seconds`).
pub const recovery_probe_after_seconds = 30;
// Smoothing of the latency evaluator's measurement: each time-to-first-byte
// sample moves the stored value by 1/8 of the difference.
pub const latency_ewma_weight = 8;

pub const ModelStatus = struct {
    reachable: std.atomic.Value(bool) = .init(true),
    has_quota: std.atomic.Value(bool) = .init(true),
    // Smoothed time to first byte of 2xx responses in microseconds; 0 means
    // never measured. Error statuses never feed it: a fast 401/404/429/5xx
    // must not make a remote look fast.
    latency_us: std.atomic.Value(u64) = .init(0),
    last_updated: std.atomic.Value(i64) = .init(0),
    // At most one in-flight probe per remote. Only the request whose
    // selection reserved it (`CompiledModel.selectRemote` reports
    // `holds_probe`) releases it, exactly once, through `releaseProbe`; status
    // updates never touch it, so a request that does not own the probe can
    // never clear another request's reservation.
    probe_reserved: std.atomic.Value(bool) = .init(false),

    pub fn usable(self: *const ModelStatus) bool {
        return self.reachable.load(.acquire) and self.has_quota.load(.acquire);
    }

    // Reserve the single probe of an unusable remote once its cooldown
    // elapsed: `recovery_probe_after_seconds` after it became unreachable, or
    // `quota_probe_after_seconds` after a definitive quota exhaustion. Every
    // evaluator uses it, so neither one transport failure nor one quota
    // response excludes a remote for good.
    pub fn reserveRecoveryProbe(self: *ModelStatus, now: i64, quota_probe_after_seconds: u32) bool {
        if (!self.reachable.load(.acquire)) return self.reserveDueProbe(now, recovery_probe_after_seconds);
        if (!self.has_quota.load(.acquire)) return self.reserveDueProbe(now, quota_probe_after_seconds);
        return false;
    }

    // Reserve the probe to take the first latency measurement of a remote
    // that has none, so exploration sends one request at a time. A remote
    // never used is due at once; after a completion that did not measure it
    // (an error status) the next attempt waits the recovery cooldown, so a
    // remote that keeps failing fast receives one request per cooldown.
    pub fn reserveLatencyProbe(self: *ModelStatus, now: i64) bool {
        if (self.latency_us.load(.acquire) != 0) return false;
        return self.reserveDueProbe(now, recovery_probe_after_seconds);
    }

    fn reserveDueProbe(self: *ModelStatus, now: i64, probe_after_seconds: u32) bool {
        const updated = self.last_updated.load(.acquire);
        if (updated > 0 and (now <= updated or now - updated < probe_after_seconds)) return false;
        return self.probe_reserved.cmpxchgStrong(false, true, .acq_rel, .acquire) == null;
    }

    pub fn completeHttp(self: *ModelStatus, status: u16, definitive_quota_exhaustion: bool, first_byte_us: u64, now: i64) void {
        self.reachable.store(true, .release);
        const success = status >= 200 and status < 300;
        if (success) self.recordLatency(first_byte_us);
        if (definitive_quota_exhaustion) {
            self.has_quota.store(false, .release);
        } else if (success) {
            self.has_quota.store(true, .release);
        }
        self.last_updated.store(now, .release);
    }

    pub fn completeTransportFailure(self: *ModelStatus, now: i64) void {
        self.reachable.store(false, .release);
        self.last_updated.store(now, .release);
    }

    // Only the owner of an inconclusive transport probe calls this before
    // releasing it. Preserve health/quota/latency, but start a fresh cooldown
    // so a bounded-response failure or post-head timeout cannot hot-loop probes.
    pub fn completeInconclusiveProbe(self: *ModelStatus, now: i64) void {
        self.last_updated.store(now, .release);
    }

    // Fold one time-to-first-byte sample into the smoothed latency: the first
    // sample seeds it, later ones move it by 1/`latency_ewma_weight` of the
    // difference. Completions on other shards race through the CAS loop, so
    // no sample is lost and no lock is taken.
    fn recordLatency(self: *ModelStatus, sample_us: u64) void {
        const sample = @max(sample_us, 1);
        var current = self.latency_us.load(.acquire);
        while (true) {
            const next = if (current == 0) sample else smoothLatency(current, sample);
            current = self.latency_us.cmpxchgWeak(current, next, .acq_rel, .acquire) orelse return;
        }
    }

    // Release the probe reservation. Only its owner may call this; the owner
    // records its status outcome first so the next reservation observes it.
    pub fn releaseProbe(self: *ModelStatus) void {
        self.probe_reserved.store(false, .release);
    }
};

// Integer EWMA step without signed arithmetic or overflow: the result always
// lies between `current` and `sample`.
fn smoothLatency(current: u64, sample: u64) u64 {
    if (sample >= current) return current + (sample - current) / latency_ewma_weight;
    return current - (current - sample) / latency_ewma_weight;
}

const Entry = struct {
    allocator: std.mem.Allocator,
    references: std.atomic.Value(u32) = .init(1),
    id: []u8,
    provider_id: []u8,
    upstream_model: []u8,
    status: ModelStatus = .{},

    fn retain(self: *Entry) void {
        const previous = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(previous > 0);
    }

    fn release(self: *Entry) void {
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        self.allocator.free(self.upstream_model);
        self.allocator.free(self.provider_id);
        self.allocator.free(self.id);
        self.allocator.destroy(self);
    }
};

pub const StatusHandle = struct {
    entry: ?*Entry = null,

    pub fn deinit(self: StatusHandle) void {
        if (self.entry) |entry| entry.release();
    }

    pub fn get(self: StatusHandle) *ModelStatus {
        return &self.entry.?.status;
    }
};

pub const ModelStatusRegistry = struct {
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,

    pub fn init(allocator: std.mem.Allocator) ModelStatusRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ModelStatusRegistry) void {
        var iterator = self.entries.iterator();
        while (iterator.next()) |item| item.value_ptr.*.release();
        self.entries.deinit(self.allocator);
    }

    // Compilation is the only locked path. Serving accesses the retained entry
    // directly through atomics. Removed IDs stay cached up to the coherent
    // snapshot maximum; replaced entries drain with old catalog generations.
    pub fn getOrCreate(self: *ModelStatusRegistry, id: []const u8, provider_id: []const u8, upstream_model: []const u8) !StatusHandle {
        std.Io.Threaded.mutexLock(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        if (self.entries.get(id)) |entry| {
            if (std.mem.eql(u8, entry.provider_id, provider_id) and std.mem.eql(u8, entry.upstream_model, upstream_model)) {
                entry.retain();
                return .{ .entry = entry };
            }
            const replacement = try createEntry(self.allocator, id, provider_id, upstream_model);
            self.entries.getPtr(id).?.* = replacement;
            entry.release();
            replacement.retain();
            return .{ .entry = replacement };
        }
        if (self.entries.count() >= max_total_model_remotes) return error.ModelStatusRegistryFull;
        const entry = try createEntry(self.allocator, id, provider_id, upstream_model);
        errdefer entry.release();
        try self.entries.putNoClobber(self.allocator, entry.id, entry);
        entry.retain();
        return .{ .entry = entry };
    }
};

fn createEntry(allocator: std.mem.Allocator, id: []const u8, provider_id: []const u8, upstream_model: []const u8) !*Entry {
    const entry = try allocator.create(Entry);
    errdefer allocator.destroy(entry);
    const owned_id = try allocator.dupe(u8, id);
    errdefer allocator.free(owned_id);
    const owned_provider = try allocator.dupe(u8, provider_id);
    errdefer allocator.free(owned_provider);
    const owned_upstream = try allocator.dupe(u8, upstream_model);
    entry.* = .{ .allocator = allocator, .id = owned_id, .provider_id = owned_provider, .upstream_model = owned_upstream };
    return entry;
}

test "registry reuses unchanged status and resets changed configuration" {
    var registry = ModelStatusRegistry.init(std.testing.allocator);
    defer registry.deinit();
    const first = try registry.getOrCreate("remote", "provider", "model");
    defer first.deinit();
    first.get().has_quota.store(false, .release);
    const reused = try registry.getOrCreate("remote", "provider", "model");
    defer reused.deinit();
    try std.testing.expect(first.get() == reused.get());
    const changed = try registry.getOrCreate("remote", "provider", "other");
    defer changed.deinit();
    try std.testing.expect(first.get() != changed.get());
    try std.testing.expect(changed.get().has_quota.load(.acquire));
}

test "latency is an integer moving average of time-to-first-byte samples" {
    var status: ModelStatus = .{};
    try std.testing.expect(status.reserveLatencyProbe(1));
    try std.testing.expect(!status.reserveLatencyProbe(1));
    status.completeHttp(200, false, 8_000, 1);
    status.releaseProbe();
    // The first sample seeds the average; a measured remote is not explored.
    try std.testing.expectEqual(@as(u64, 8_000), status.latency_us.load(.acquire));
    try std.testing.expect(!status.reserveLatencyProbe(100));
    // One slow sample moves it by an eighth of the difference, not all the way.
    status.completeHttp(200, false, 88_000, 2);
    try std.testing.expectEqual(@as(u64, 18_000), status.latency_us.load(.acquire));
    status.completeHttp(200, false, 2_000, 3);
    try std.testing.expectEqual(@as(u64, 16_000), status.latency_us.load(.acquire));
    // A zero sample still leaves a nonzero measurement.
    var fresh: ModelStatus = .{};
    fresh.completeHttp(200, false, 0, 1);
    try std.testing.expectEqual(@as(u64, 1), fresh.latency_us.load(.acquire));
    // Repeated samples converge to their value.
    for (0..200) |_| status.completeHttp(200, false, 40_000, 4);
    try std.testing.expect(status.latency_us.load(.acquire) > 39_900 and status.latency_us.load(.acquire) <= 40_000);
    // Error statuses never move the measurement, however fast they answer.
    for ([_]u16{ 401, 404, 429, 500, 503 }) |error_status| status.completeHttp(error_status, false, 30, 5);
    try std.testing.expect(status.latency_us.load(.acquire) > 39_900 and status.latency_us.load(.acquire) <= 40_000);
}

test "an error response neither measures a remote nor lets exploration hot-loop" {
    var status: ModelStatus = .{};
    try std.testing.expect(status.reserveLatencyProbe(100));
    status.completeHttp(401, false, 30, 100);
    status.releaseProbe();
    try std.testing.expectEqual(@as(u64, 0), status.latency_us.load(.acquire));
    // Still unmeasured, but the next exploration waits the recovery cooldown.
    try std.testing.expect(!status.reserveLatencyProbe(100));
    try std.testing.expect(!status.reserveLatencyProbe(100 + recovery_probe_after_seconds - 1));
    try std.testing.expect(status.reserveLatencyProbe(100 + recovery_probe_after_seconds));
}

test "inconclusive transport probes retain health and wait a new cooldown" {
    var status: ModelStatus = .{};
    status.completeTransportFailure(100);
    try std.testing.expect(status.reserveRecoveryProbe(130, 10));
    status.completeInconclusiveProbe(140);
    status.releaseProbe();
    try std.testing.expect(!status.reachable.load(.acquire));
    try std.testing.expect(status.has_quota.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), status.latency_us.load(.acquire));
    try std.testing.expect(!status.reserveRecoveryProbe(169, 10));
    try std.testing.expect(status.reserveRecoveryProbe(170, 10));
    status.releaseProbe();

    var quota: ModelStatus = .{};
    quota.completeHttp(429, true, 0, 100);
    try std.testing.expect(quota.reserveRecoveryProbe(110, 10));
    quota.completeInconclusiveProbe(115);
    quota.releaseProbe();
    try std.testing.expect(quota.reachable.load(.acquire));
    try std.testing.expect(!quota.has_quota.load(.acquire));
    try std.testing.expect(!quota.reserveRecoveryProbe(124, 10));
    try std.testing.expect(quota.reserveRecoveryProbe(125, 10));
    quota.releaseProbe();
}
