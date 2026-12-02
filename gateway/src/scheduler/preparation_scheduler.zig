const std = @import("std");
const messages = @import("kosmoy-gateway-upstream").messages;

pub const Stage = union(enum) {
    preparation,
    pending_admission,
    transport: u16,
    cancelled,
};

pub const Token = u64;

pub const CancelResult = enum {
    worker_owned,
    transport_owned,
    wrong_shard,
};

const empty_stage: u32 = 0;
const preparation_stage: u32 = 1;
const pending_admission_stage: u32 = 2;
const cancelled_stage: u32 = 3;
// A slot which has issued its last representable bit-63-clear generation is
// retired permanently. It is neither live nor claimable, so an ancient token
// can never become valid again after generation exhaustion.
const exhausted_stage: u32 = 4;
const transport_stage: u32 = 0x1_0000;
const max_generation: u32 = 0x7fff_ffff;

// Fixed open addressing probes on insertion. Collisions beyond this bound are
// treated as full: `insert` returns `DirectoryFull` without scanning the
// remaining capacity, so a near-full directory never pays an O(capacity)
// scan on the admission path.
pub const max_probes = 32;

// A request receives one generation-stamped slot at submission. Every later
// operation carries that token, avoiding hashing and locking on the normal path.
// A stale token cannot mutate a slot after removal and reuse.
pub const RequestDirectory = struct {
    allocator: std.mem.Allocator,
    slots: []std.atomic.Value(u64),
    allocation_cursor: std.atomic.Value(usize) = .init(0),

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !RequestDirectory {
        const slots = try allocator.alloc(std.atomic.Value(u64), @max(capacity, 1));
        for (slots) |*slot| slot.* = .init(0);
        return .{ .allocator = allocator, .slots = slots };
    }

    pub fn deinit(self: *RequestDirectory) void {
        self.allocator.free(self.slots);
        self.* = undefined;
    }

    pub fn insert(self: *RequestDirectory, preparation_worker_id: u16) !Token {
        _ = preparation_worker_id;
        var saw_exhausted = false;
        const preferred = self.allocation_cursor.fetchAdd(1, .monotonic) % self.slots.len;
        if (self.claim(preferred)) |token| return token else |err| switch (err) {
            error.SlotUnavailable => {},
            error.RequestIdExhausted => saw_exhausted = true,
        }

        // Collisions are uncommon for monotonic IDs. Start overflow probing at a
        // rotating point so one occupied preferred slot does not create a convoy.
        // Probing is bounded to `max_probes` total claims: saturation returns
        // `DirectoryFull` without a full-capacity scan, and a retired slot's
        // `RequestIdExhausted` still wins over `DirectoryFull` when observed.
        const fallback = (preferred + 1) % self.slots.len;
        var probed: usize = 1;
        while (probed < max_probes) : (probed += 1) {
            const index = (fallback + probed - 1) % self.slots.len;
            if (index == preferred) continue;
            const claimed = self.claim(index);
            if (claimed) |token| return token else |err| {
                switch (err) {
                    error.SlotUnavailable => {},
                    error.RequestIdExhausted => saw_exhausted = true,
                }
            }
        }
        if (saw_exhausted) return error.RequestIdExhausted;
        return error.DirectoryFull;
    }

    pub fn setStage(self: *RequestDirectory, token: Token, next_stage: Stage) bool {
        const slot = self.slotFor(token) orelse return false;
        const generation = tokenGeneration(token);
        var current = slot.load(.acquire);
        while (wordGeneration(current) == generation) {
            const current_stage = wordStage(current);
            // Empty and retired slots have no live Stage. In particular, the
            // final stale token shares the retired slot's generation and must
            // not be able to revive it through a stage transition.
            if (decodeStage(current_stage) == null or current_stage == cancelled_stage) return false;
            const next = makeWord(generation, encodeStage(next_stage));
            if (slot.cmpxchgWeak(current, next, .acq_rel, .acquire)) |observed| {
                current = observed;
            } else return true;
        }
        return false;
    }

    // Worker identity lives in RequestToken, not directory storage. Validate
    // that the existing generation-stamped entry is still in preparation so a
    // raced cancellation cannot be restamped onto an alternate worker.
    pub fn restampPreparation(self: *RequestDirectory, token: Token) bool {
        const slot = self.slotFor(token) orelse return false;
        const generation = tokenGeneration(token);
        const expected = makeWord(generation, preparation_stage);
        return slot.cmpxchgStrong(expected, expected, .acquire, .acquire) == null;
    }

    pub fn cancelFromShard(self: *RequestDirectory, shard_id: u16, token: Token) ?CancelResult {
        const slot = self.slotFor(token) orelse return null;
        const generation = tokenGeneration(token);
        var current = slot.load(.acquire);
        while (wordGeneration(current) == generation and wordStage(current) != empty_stage) {
            const previous = decodeStage(wordStage(current)) orelse return null;
            const result: CancelResult = switch (previous) {
                .transport => |owner| if (owner == shard_id) .transport_owned else return .wrong_shard,
                .preparation, .pending_admission, .cancelled => .worker_owned,
            };
            if (slot.cmpxchgWeak(current, makeWord(generation, cancelled_stage), .acq_rel, .acquire)) |observed| {
                current = observed;
            } else return result;
        }
        return null;
    }

    pub fn stage(self: *const RequestDirectory, token: Token) ?Stage {
        const slot = self.slotFor(token) orelse return null;
        const current = slot.load(.acquire);
        if (wordGeneration(current) != tokenGeneration(token)) return null;
        return decodeStage(wordStage(current));
    }

    pub fn remove(self: *RequestDirectory, token: Token) bool {
        const slot = self.slotFor(token) orelse return false;
        const generation = tokenGeneration(token);
        var current = slot.load(.acquire);
        while (wordGeneration(current) == generation and wordStage(current) != empty_stage) {
            // `exhausted_stage` deliberately retains the final generation, so
            // generation equality alone is insufficient. It is not a live
            // request and must never be cleared back to a claimable empty slot.
            if (decodeStage(wordStage(current)) == null) return false;
            if (slot.cmpxchgWeak(current, makeWord(generation, empty_stage), .acq_rel, .acquire)) |observed| {
                current = observed;
            } else return true;
        }
        return false;
    }

    pub fn count(self: *const RequestDirectory) usize {
        var total: usize = 0;
        for (self.slots) |*slot| total += @intFromBool(decodeStage(wordStage(slot.load(.acquire))) != null);
        return total;
    }

    fn claim(self: *RequestDirectory, index: usize) error{ SlotUnavailable, RequestIdExhausted }!Token {
        const slot = &self.slots[index];
        const current = slot.load(.acquire);
        if (wordStage(current) == exhausted_stage) return error.RequestIdExhausted;
        if (wordStage(current) != empty_stage) return error.SlotUnavailable;
        const previous_generation = wordGeneration(current);
        if (previous_generation == max_generation) {
            if (slot.cmpxchgStrong(current, makeWord(previous_generation, exhausted_stage), .acq_rel, .acquire) != null)
                return error.SlotUnavailable;
            return error.RequestIdExhausted;
        }
        const generation = previous_generation + 1;
        const claimed = makeWord(generation, preparation_stage);
        if (slot.cmpxchgStrong(current, claimed, .acq_rel, .acquire) != null) return error.SlotUnavailable;
        return messages.makeDirectoryRequestId(makeToken(index, generation)) catch unreachable;
    }

    fn slotFor(self: *const RequestDirectory, token: Token) ?*std.atomic.Value(u64) {
        const index = tokenIndex(token);
        if (index >= self.slots.len) return null;
        return &self.slots[index];
    }
};

fn encodeStage(stage: Stage) u32 {
    return switch (stage) {
        .preparation => preparation_stage,
        .pending_admission => pending_admission_stage,
        .transport => |id| transport_stage | id,
        .cancelled => cancelled_stage,
    };
}

fn decodeStage(stage: u32) ?Stage {
    return switch (stage) {
        empty_stage => null,
        preparation_stage => .preparation,
        pending_admission_stage => .pending_admission,
        cancelled_stage => .cancelled,
        else => if (stage & 0xffff_0000 == transport_stage)
            .{ .transport = @truncate(stage) }
        else
            null,
    };
}

fn makeWord(generation: u32, stage: u32) u64 {
    return @as(u64, generation) << 32 | stage;
}

fn wordGeneration(word: u64) u32 {
    return @truncate(word >> 32);
}

fn wordStage(word: u64) u32 {
    return @truncate(word);
}

fn makeToken(index: usize, generation: u32) Token {
    return @as(u64, generation) << 32 | @as(u32, @intCast(index));
}

fn tokenGeneration(token: Token) u32 {
    return @truncate(token >> 32);
}

fn tokenIndex(token: Token) usize {
    return @as(u32, @truncate(token));
}

test "request directory cancellation closes handoff state" {
    var directory = try RequestDirectory.init(std.testing.allocator, 2);
    defer directory.deinit();
    const token = try directory.insert(1);
    try std.testing.expect(directory.setStage(token, .{ .transport = 3 }));
    try std.testing.expectEqual(CancelResult.transport_owned, directory.cancelFromShard(3, token).?);
    try std.testing.expectEqual(Stage.cancelled, directory.stage(token).?);
    try std.testing.expect(directory.remove(token));
    try std.testing.expectEqual(@as(usize, 0), directory.count());
}

test "request directory stale token cannot mutate reused slot" {
    var directory = try RequestDirectory.init(std.testing.allocator, 1);
    defer directory.deinit();
    const stale = try directory.insert(0);
    try std.testing.expect(directory.remove(stale));
    const current = try directory.insert(0);
    try std.testing.expect(stale != current);
    try std.testing.expect(directory.cancelFromShard(0, stale) == null);
    try std.testing.expectEqual(Stage.preparation, directory.stage(current).?);
}

test "request directory restamps only a live preparation generation" {
    var directory = try RequestDirectory.init(std.testing.allocator, 1);
    defer directory.deinit();
    const token = try directory.insert(0);
    try std.testing.expect(directory.restampPreparation(token));
    _ = directory.cancelFromShard(0, token);
    try std.testing.expect(!directory.restampPreparation(token));
}

test "request directory retires a slot before generation recurrence" {
    var directory = try RequestDirectory.init(std.testing.allocator, 1);
    defer directory.deinit();
    directory.slots[0].store(makeWord(max_generation, preparation_stage), .release);
    const final_token = makeToken(0, max_generation);
    try std.testing.expect(directory.remove(final_token));
    try std.testing.expectError(error.RequestIdExhausted, directory.insert(0));
    try std.testing.expectEqual(@as(usize, 0), directory.count());
    try std.testing.expect(directory.stage(final_token) == null);
    try std.testing.expect(!directory.setStage(final_token, .preparation));
    try std.testing.expect(directory.cancelFromShard(0, final_token) == null);
    try std.testing.expect(!directory.remove(final_token));
    try std.testing.expectError(error.RequestIdExhausted, directory.insert(0));
}

test "request directory allocates bounded collision fallback" {
    var directory = try RequestDirectory.init(std.testing.allocator, 4);
    defer directory.deinit();
    var tokens: [4]Token = undefined;
    for (&tokens) |*token| token.* = try directory.insert(0);
    try std.testing.expectError(error.DirectoryFull, directory.insert(0));
    for (tokens) |token| try std.testing.expect(directory.remove(token));
    try std.testing.expectEqual(@as(usize, 0), directory.count());
}

test "request directory saturation returns full without scanning all capacity" {
    // The first 32 probed slots (preferred 0 + the next 31) are occupied while
    // slot 33 is free. Insertion must return `DirectoryFull` after 32 probes
    // instead of scanning the remaining capacity.
    const capacity = 40;
    var directory = try RequestDirectory.init(std.testing.allocator, capacity);
    defer directory.deinit();
    for (0..max_probes) |index| {
        directory.slots[index].store(makeWord(1, preparation_stage), .release);
    }
    try std.testing.expectError(error.DirectoryFull, directory.insert(0));
    try std.testing.expectEqual(@as(usize, max_probes), directory.count());

    // Freeing a slot inside the probed window makes the next insert succeed;
    // the slot beyond the window is never reached.
    directory.slots[2].store(makeWord(0, empty_stage), .release);
    const token = try directory.insert(0);
    try std.testing.expect(directory.remove(token));
}

test "request directory probes are exhausted before retired slots win" {
    var directory = try RequestDirectory.init(std.testing.allocator, 4);
    defer directory.deinit();
    directory.slots[0].store(makeWord(max_generation, exhausted_stage), .release);
    for (1..4) |index| directory.slots[index].store(makeWord(1, preparation_stage), .release);
    // The preferred slot is retired; all other slots are occupied. The bounded
    // probe sees the retired slot first, so RequestIdExhausted wins over
    // DirectoryFull for a slot that can never be reclaimed.
    try std.testing.expectError(error.RequestIdExhausted, directory.insert(0));
}
