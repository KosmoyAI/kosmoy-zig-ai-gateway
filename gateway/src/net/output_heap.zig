const std = @import("std");
const types = @import("kosmoy-gateway-platform");
const tombstones = @import("tombstones.zig");

// Max-heap over live sessions keyed by queued `output_bytes`, with a
// deterministic tie-break on session id. It is the shard's replacement for the
// full-session scan used to pick the output-budget eviction victim:
// eviction is O(1) for the candidate plus O(log clients) maintenance, and the
// storage is preallocated to `max_clients_per_shard` at startup so no
// serving-path allocation can fail.
//
// The position map and the heap must be preallocated (`preallocate`) before
// use. Every position update is `putAssumeCapacity`: the invariants
// `position.len == heap.len <= max_entries` and one heap entry per live session
// guarantee capacity, so an allocation failure can never leave a heap entry
// without its position mapping (or a stale mapping for a displaced session).
// The unit tests preallocate to pin exactly this production contract.
//
// Every mutation is eager and runs on the owning shard thread:
//   - enqueue: `upsert(session_id, output_bytes + added)` before the charge,
//   - write drain: `upsert(session_id, session.output_bytes)` after release,
//   - close: `remove(session_id)`.
// A stale entry (session gone, or bytes that no longer match) is dropped
// defensively on eviction rather than trusted.
pub const Entry = struct {
    output_bytes: usize,
    session_id: types.SessionId,
};

pub const OutputHeap = struct {
    heap: std.ArrayListUnmanaged(Entry) = .empty,
    // session_id -> index into `heap`, for O(1) update/remove.
    position: std.AutoHashMapUnmanaged(types.SessionId, usize) = .empty,
    // Position-map removals (tombstones) since the last rehash; every
    // response that drains to zero bytes removes its entry. See
    // `rehashIfFragmented`.
    position_removals: usize = 0,

    pub fn preallocate(self: *OutputHeap, allocator: std.mem.Allocator, max_entries: usize) !void {
        try self.heap.ensureTotalCapacity(allocator, max_entries);
        try self.position.ensureTotalCapacity(allocator, @intCast(max_entries));
    }

    pub fn deinit(self: *OutputHeap, allocator: std.mem.Allocator) void {
        self.heap.deinit(allocator);
        self.position.deinit(allocator);
        self.* = .{};
    }

    pub fn count(self: *const OutputHeap) usize {
        return self.heap.items.len;
    }

    fn greater(a: Entry, b: Entry) bool {
        if (a.output_bytes != b.output_bytes) return a.output_bytes > b.output_bytes;
        return a.session_id > b.session_id;
    }

    // Insert or update the entry for `session_id`. A session with no queued
    // output is not an eviction candidate and is removed from the heap, so the
    // heap only ever holds positive-bytes entries. The heap and position map
    // are preallocated to `max_clients_per_shard` and always hold at
    // most one entry per live session, so every position update below uses the
    // capacity-asserting variants: no serving-path heap mutation can allocate
    // or fail after startup preallocation.
    pub fn upsert(self: *OutputHeap, session_id: types.SessionId, output_bytes: usize) void {
        if (output_bytes == 0) return self.remove(session_id);
        if (self.position.get(session_id)) |index| {
            const previous = self.heap.items[index].output_bytes;
            self.heap.items[index].output_bytes = output_bytes;
            if (output_bytes > previous) {
                self.siftUp(index);
            } else {
                self.siftDown(index);
            }
        } else {
            std.debug.assert(self.heap.items.len < self.heap.capacity);
            self.heap.appendAssumeCapacity(.{ .output_bytes = output_bytes, .session_id = session_id });
            const index = self.heap.items.len - 1;
            self.position.putAssumeCapacity(session_id, index);
            self.siftUp(index);
        }
    }

    pub fn remove(self: *OutputHeap, session_id: types.SessionId) void {
        const index = self.position.get(session_id) orelse return;
        _ = self.position.remove(session_id);
        self.position_removals += 1;
        const last = self.heap.pop().?;
        if (index == self.heap.items.len) return;
        self.heap.items[index] = last;
        self.position.putAssumeCapacity(last.session_id, index);
        self.siftDown(index);
        self.siftUp(index);
    }

    pub fn peekMax(self: *const OutputHeap) ?Entry {
        if (self.heap.items.len == 0) return null;
        return self.heap.items[0];
    }

    pub fn popMax(self: *OutputHeap) ?Entry {
        const max = self.peekMax() orelse return null;
        _ = self.position.remove(max.session_id);
        self.position_removals += 1;
        const last = self.heap.pop().?;
        if (self.heap.items.len > 0) {
            self.heap.items[0] = last;
            // The position entry removed above guarantees capacity for the
            // displaced session, so this update cannot fail; doing it before
            // the sift keeps the mapping consistent on every path.
            self.position.putAssumeCapacity(last.session_id, 0);
            self.siftDown(0);
        }
        return max;
    }

    // Rehash the position map in place once its tombstones reach the
    // `tombstones.rehashIfDue` budget. Allocation-free; heap indices are the
    // map values, so the heap itself is untouched.
    pub fn rehashIfFragmented(self: *OutputHeap) void {
        _ = tombstones.rehashIfDue(&self.position, &self.position_removals);
    }

    fn siftUp(self: *OutputHeap, start: usize) void {
        var index = start;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (!greater(self.heap.items[index], self.heap.items[parent])) break;
            self.swap(index, parent);
            index = parent;
        }
    }

    fn siftDown(self: *OutputHeap, start: usize) void {
        var index = start;
        while (true) {
            const left = 2 * index + 1;
            if (left >= self.heap.items.len) break;
            const right = left + 1;
            var largest = left;
            if (right < self.heap.items.len and greater(self.heap.items[right], self.heap.items[left])) largest = right;
            if (!greater(self.heap.items[largest], self.heap.items[index])) break;
            self.swap(index, largest);
            index = largest;
        }
    }

    // Both position entries already exist, so the updates never grow the map;
    // `putAssumeCapacity` keeps the structure consistent by construction.
    fn swap(self: *OutputHeap, a: usize, b: usize) void {
        std.mem.swap(Entry, &self.heap.items[a], &self.heap.items[b]);
        self.position.putAssumeCapacity(self.heap.items[a].session_id, a);
        self.position.putAssumeCapacity(self.heap.items[b].session_id, b);
    }
};

test "output heap tracks the largest holder under churn" {
    var heap: OutputHeap = .{};
    defer heap.deinit(std.testing.allocator);
    try heap.preallocate(std.testing.allocator, 64);
    heap.upsert(1, 20);
    heap.upsert(2, 10);
    heap.upsert(3, 30);
    try std.testing.expectEqual(Entry{ .output_bytes = 30, .session_id = 3 }, heap.peekMax().?);
    heap.upsert(2, 40);
    try std.testing.expectEqual(Entry{ .output_bytes = 40, .session_id = 2 }, heap.peekMax().?);
    heap.upsert(3, 0);
    heap.upsert(1, 0);
    heap.upsert(2, 0);
    try std.testing.expect(heap.peekMax() == null);
    try std.testing.expectEqual(@as(usize, 0), heap.count());
}

test "output heap ties break deterministically on session id" {
    var heap: OutputHeap = .{};
    defer heap.deinit(std.testing.allocator);
    try heap.preallocate(std.testing.allocator, 64);
    heap.upsert(5, 100);
    heap.upsert(9, 100);
    heap.upsert(2, 100);
    try std.testing.expectEqual(Entry{ .output_bytes = 100, .session_id = 9 }, heap.peekMax().?);
    _ = heap.popMax().?;
    try std.testing.expectEqual(Entry{ .output_bytes = 100, .session_id = 5 }, heap.peekMax().?);
    _ = heap.popMax().?;
    try std.testing.expectEqual(Entry{ .output_bytes = 100, .session_id = 2 }, heap.peekMax().?);
}

test "output heap removal and repeated pop keep the heap ordered" {
    var heap: OutputHeap = .{};
    defer heap.deinit(std.testing.allocator);
    try heap.preallocate(std.testing.allocator, 64);
    for (0..32) |index| {
        heap.upsert(@intCast(index + 1), index * 7);
    }
    heap.remove(17);
    var previous: usize = std.math.maxInt(usize);
    while (heap.popMax()) |entry| {
        try std.testing.expect(entry.output_bytes <= previous);
        previous = entry.output_bytes;
        try std.testing.expect(entry.session_id != 17);
    }
}

test "output heap position map recovers free slots under response churn" {
    var heap: OutputHeap = .{};
    defer heap.deinit(std.testing.allocator);
    try heap.preallocate(std.testing.allocator, 64);
    const capacity: usize = heap.position.capacity();
    // A few long-lived holders plus a stream of responses that each queue
    // output and drain it back to zero, as keep-alive and new connections do.
    for (1..9) |index| heap.upsert(@intCast(index), index * 100);
    var session_id: types.SessionId = 1000;
    for (0..20_000) |_| {
        heap.upsert(session_id, 64);
        heap.upsert(session_id, 0);
        session_id += 1;
        // One shard-loop turn.
        heap.rehashIfFragmented();
    }
    try std.testing.expect(tombstones.freeSlots(heap.position) >= (capacity - heap.count()) * 3 / 4);
    try std.testing.expectEqual(@as(usize, 8), heap.count());
    try std.testing.expectEqual(Entry{ .output_bytes = 800, .session_id = 8 }, heap.peekMax().?);
    var previous: usize = std.math.maxInt(usize);
    while (heap.popMax()) |entry| {
        try std.testing.expect(entry.output_bytes <= previous);
        previous = entry.output_bytes;
    }
}
