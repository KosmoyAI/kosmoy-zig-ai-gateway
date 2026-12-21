const std = @import("std");
const types = @import("kosmoy-gateway-platform");

// Tombstone upkeep for the shard's preallocated session-keyed hash maps (the
// session table and the output heap's position map).
//
// `std.HashMapUnmanaged` deletes by leaving a tombstone and only rehashes when
// it grows. These maps are sized once at startup and never grow: every insert
// is paired with a later removal, so `available` stays balanced. Session ids
// are monotonic, so a new id rarely reuses an old tombstone; after enough
// churn every free slot is a tombstone and a lookup miss probes the whole
// table (microseconds per lookup at the default 65,536 clients per shard).
//
// Each owner counts its removals since the last rehash (an upper bound on the
// tombstones it created) and calls `rehashIfDue` from the shard loop, where no
// pointer into the map is live. Once the removals reach a quarter of the
// non-live slots, the map is rehashed in place: allocation-free, O(capacity),
// and it invalidates entry pointers.
pub const SessionKeyContext = std.hash_map.AutoContext(types.SessionId);

pub fn rehashIfDue(map: anytype, removals: *usize) bool {
    const capacity: usize = map.capacity();
    if (capacity == 0) return false;
    const budget = @max((capacity - map.count()) / 4, 1);
    if (removals.* < budget) return false;
    map.rehash(SessionKeyContext{});
    removals.* = 0;
    return true;
}

pub fn freeSlots(map: anytype) usize {
    const metadata = map.metadata orelse return 0;
    var free: usize = 0;
    for (metadata[0..map.capacity()]) |slot| {
        if (slot.isFree()) free += 1;
    }
    return free;
}

test "session id churn keeps free slots once removals trigger a rehash" {
    const allocator = std.testing.allocator;
    var map: std.AutoHashMapUnmanaged(types.SessionId, u64) = .empty;
    defer map.deinit(allocator);
    try map.ensureTotalCapacity(allocator, 64);
    const capacity: usize = map.capacity();
    var removals: usize = 0;
    const live: types.SessionId = 16;
    var next: types.SessionId = 1;
    while (next <= live) : (next += 1) map.putAssumeCapacity(next, next);

    var rehashes: usize = 0;
    for (0..20_000) |_| {
        map.putAssumeCapacity(next, next);
        try std.testing.expect(map.remove(next - live));
        removals += 1;
        next += 1;
        if (rehashIfDue(&map, &removals)) rehashes += 1;
        // Tombstones never exceed the budget, so at least three quarters of
        // the non-live slots stay free.
        try std.testing.expect(freeSlots(map) >= (capacity - map.count()) * 3 / 4);
    }
    try std.testing.expect(rehashes > 0);
    // Every live entry survives the in-place rehashes.
    var key = next - live;
    while (key < next) : (key += 1) try std.testing.expectEqual(key, map.get(key).?);
    try std.testing.expectEqual(@as(u32, live), map.count());
}
