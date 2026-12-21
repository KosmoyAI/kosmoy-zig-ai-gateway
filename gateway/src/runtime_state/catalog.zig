const std = @import("std");
const catalog_mod = @import("kosmoy-gateway-catalog");

// Exact ownership for one immutable serving-catalog generation. The manager,
// gateways and in-flight prepared requests each own one reference. Releasing the
// final reference destroys both the catalog (including provider secrets) and
// this envelope; unrelated generations never delay that cleanup.
pub const Generation = struct {
    allocator: std.mem.Allocator,
    catalog_ptr: *catalog_mod.Catalog,
    id: u64,
    references: std.atomic.Value(usize) = .init(1),
    destruction_counter: ?*std.atomic.Value(usize) = null,

    fn retain(self: *Generation) void {
        const previous = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(previous > 0 and previous < std.math.maxInt(usize));
    }

    fn release(self: *Generation) void {
        const previous = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous > 0);
        if (previous != 1) return;
        self.catalog_ptr.destroy();
        if (self.destruction_counter) |counter| _ = counter.fetchAdd(1, .monotonic);
        self.allocator.destroy(self);
    }
};

pub const RuntimeHandle = struct {
    generation: ?*Generation = null,

    pub fn clone(self: RuntimeHandle) RuntimeHandle {
        const generation = self.generation orelse return .{};
        generation.retain();
        return .{ .generation = generation };
    }

    pub fn catalog(self: RuntimeHandle) *const catalog_mod.Catalog {
        return self.generation.?.catalog_ptr;
    }

    // True when the handle retains a generation. Used by cost stamping to
    // leave a record unstamped when attribution is unavailable.
    pub fn isSet(self: RuntimeHandle) bool {
        return self.generation != null;
    }

    pub fn generationId(self: RuntimeHandle) u64 {
        return if (self.generation) |generation| generation.id else 0;
    }

    pub fn deinit(self: RuntimeHandle) void {
        if (self.generation) |generation| generation.release();
    }
};

pub const RuntimeManager = struct {
    allocator: std.mem.Allocator,
    active: std.atomic.Value(*Generation) = .init(undefined),
    // Mutated only by the serialized startup/control publication thread.
    next_generation_id: u64 = 2,

    // Consumes `initial` on success and every error.
    pub fn init(allocator: std.mem.Allocator, initial: *catalog_mod.Catalog) !*RuntimeManager {
        const generation = createGeneration(allocator, initial, 1) catch |err| {
            initial.destroy();
            return err;
        };
        errdefer generation.release();
        const manager = try allocator.create(RuntimeManager);
        manager.* = .{ .allocator = allocator, .active = .init(generation) };
        return manager;
    }

    // Wrap a fully built candidate before any gateway borrows from it. Consumes
    // `catalog` on success and every error.
    pub fn stage(self: *RuntimeManager, catalog: *catalog_mod.Catalog) !RuntimeHandle {
        const id = self.next_generation_id;
        if (id == 0) {
            catalog.destroy();
            return error.GenerationIdExhausted;
        }
        const generation = createGeneration(self.allocator, catalog, id) catch |err| {
            catalog.destroy();
            return err;
        };
        self.next_generation_id +%= 1;
        return .{ .generation = generation };
    }

    fn stageWithIdForTesting(self: *RuntimeManager, catalog: *catalog_mod.Catalog, id: u64) !RuntimeHandle {
        self.next_generation_id = id;
        return self.stage(catalog);
    }

    fn stageObservedForTesting(self: *RuntimeManager, catalog: *catalog_mod.Catalog, counter: *std.atomic.Value(usize)) !RuntimeHandle {
        const handle = try self.stage(catalog);
        handle.generation.?.destruction_counter = counter;
        return handle;
    }

    // Control-thread-only observation. Publication is serialized with these
    // calls, so retaining the loaded active pointer cannot race replacement.
    pub fn currentHandle(self: *RuntimeManager) RuntimeHandle {
        const generation = self.active.load(.acquire);
        generation.retain();
        return .{ .generation = generation };
    }

    pub fn current(self: *RuntimeManager) *const catalog_mod.Catalog {
        return self.active.load(.acquire).catalog_ptr;
    }

    // Consumes `staged` as the manager's active reference.
    pub fn publish(self: *RuntimeManager, staged: *RuntimeHandle) void {
        const next = staged.generation.?;
        staged.* = .{};
        const previous = self.active.swap(next, .release);
        previous.release();
    }

    // Call after workers, control and registries have released all handles.
    pub fn destroy(self: *RuntimeManager) void {
        self.active.load(.acquire).release();
        self.allocator.destroy(self);
    }
};

fn createGeneration(allocator: std.mem.Allocator, catalog: *catalog_mod.Catalog, id: u64) !*Generation {
    std.debug.assert(id != 0);
    const generation = try allocator.create(Generation);
    generation.* = .{ .allocator = allocator, .catalog_ptr = catalog, .id = id };
    return generation;
}

test "runtime generations are reclaimed by exact references" {
    const allocator = std.testing.allocator;
    const first = try catalog_mod.initFixture(allocator);
    const manager = try RuntimeManager.init(allocator, first);
    defer manager.destroy();

    const first_handle = manager.currentHandle();
    try std.testing.expectEqual(@as(u64, 1), first_handle.generationId());
    const second = try catalog_mod.initFixture(allocator);
    var staged = try manager.stage(second);
    try std.testing.expectEqual(@as(u64, 2), staged.generationId());
    manager.publish(&staged);
    try std.testing.expect(staged.generation == null);
    try std.testing.expect(manager.current() == second);

    // The first generation remains alive only for this exact handle. Releasing
    // it cannot affect the active second generation.
    first_handle.deinit();
    const second_handle = manager.currentHandle();
    try std.testing.expectEqual(@as(u64, 2), second_handle.generationId());
    second_handle.deinit();
}

test "staging consumes a catalog when generation allocation fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const catalog = try catalog_mod.initFixture(std.testing.allocator);
    var manager_storage = RuntimeManager{
        .allocator = failing.allocator(),
        .active = undefined,
    };
    try std.testing.expectError(error.OutOfMemory, manager_storage.stage(catalog));
}

test "generation identifiers use max u64 once and never wrap" {
    const allocator = std.testing.allocator;
    const initial = try catalog_mod.initFixture(allocator);
    const manager = try RuntimeManager.init(allocator, initial);
    defer manager.destroy();

    const last_catalog = try catalog_mod.initFixture(allocator);
    var last = try manager.stageWithIdForTesting(last_catalog, std.math.maxInt(u64));
    defer last.deinit();
    try std.testing.expectEqual(std.math.maxInt(u64), last.generationId());

    const rejected = try catalog_mod.initFixture(allocator);
    try std.testing.expectError(error.GenerationIdExhausted, manager.stage(rejected));
    const current = manager.currentHandle();
    defer current.deinit();
    try std.testing.expectEqual(@as(u64, 1), current.generationId());
}

test "current gateways retain only their exact catalog generation" {
    const allocator = std.testing.allocator;
    var destroyed: std.atomic.Value(usize) = .init(0);
    const initial = try catalog_mod.initFixture(allocator);
    const manager = try RuntimeManager.init(allocator, initial);
    manager.active.load(.monotonic).destruction_counter = &destroyed;

    // Models a gateway still retaining generation 1 while 100 unrelated
    // generations are successively published and retired.
    const old_gateway = manager.currentHandle();
    for (0..100) |_| {
        const catalog = try catalog_mod.initFixture(allocator);
        var staged = try manager.stageObservedForTesting(catalog, &destroyed);
        manager.publish(&staged);
    }
    try std.testing.expectEqual(@as(usize, 99), destroyed.load(.monotonic));

    old_gateway.deinit();
    try std.testing.expectEqual(@as(usize, 100), destroyed.load(.monotonic));
    manager.destroy();
    try std.testing.expectEqual(@as(usize, 101), destroyed.load(.monotonic));
}
