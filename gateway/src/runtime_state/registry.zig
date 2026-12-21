const std = @import("std");
const catalog_mod = @import("kosmoy-gateway-catalog");
const runtime_manager = @import("catalog.zig");
const linux = std.os.linux;

// Immutable Virtual Gateway snapshots and the locked registry that serves them.
//
// This is the gateway half of the `kosmoy-gateway-runtime-state` module. Gateways are built
// against a catalogue generation (borrowing `*const CompiledModel` pointers),
// published atomically through `Registry`, and referenced by refcounted
// `Handle` values that may outlive a registry replacement. Request preparation
// resolves models through an immutable snapshot without any I/O.

pub const max_gateways = 4096;
pub const max_models_per_gateway = 4096;
pub const max_mcps_per_gateway = 4096;
pub const max_credentials_per_gateway = 256;
pub const max_id_bytes = 64;
pub const max_name_bytes = 256;

pub const Credential = struct {
    id: []u8,
    name: []u8,

    fn deinit(self: Credential, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
    }
};

pub const AssetSet = struct {
    models: std.StringHashMapUnmanaged(*const catalog_mod.CompiledModel) = .empty,
    mcps: std.StringHashMapUnmanaged(*const catalog_mod.CompiledMcp) = .empty,

    fn deinit(self: *AssetSet, allocator: std.mem.Allocator) void {
        self.models.deinit(allocator);
        self.mcps.deinit(allocator);
    }
};

pub const VirtualGateway = struct {
    allocator: std.mem.Allocator,
    references: std.atomic.Value(usize) = .init(1),
    published: std.atomic.Value(bool) = .init(false),
    id: []u8,
    name: []u8,
    assets: AssetSet = .{},
    credentials: std.StringHashMapUnmanaged(Credential) = .empty,
    // Retains the catalog generation whose CompiledModel pointers live in
    // `assets`. Acquired before publication and released when the last handle
    // releases, so a queued gateway snapshot never outlives its catalog.
    catalog_handle: runtime_manager.RuntimeHandle = .{},

    pub fn create(allocator: std.mem.Allocator, id: []const u8, name: []const u8) !*VirtualGateway {
        try validateText(id, max_id_bytes);
        try validateText(name, max_name_bytes);
        const gateway = try allocator.create(VirtualGateway);
        errdefer allocator.destroy(gateway);
        const owned_id = try allocator.dupe(u8, id);
        errdefer allocator.free(owned_id);
        gateway.* = .{
            .allocator = allocator,
            .id = owned_id,
            .name = try allocator.dupe(u8, name),
        };
        return gateway;
    }

    pub fn addModel(self: *VirtualGateway, model: *const catalog_mod.CompiledModel) !void {
        if (self.published.load(.acquire)) return error.VirtualGatewayPublished;
        if (self.assets.models.count() >= max_models_per_gateway) return error.TooManyGatewayModels;
        const result = try self.assets.models.getOrPut(self.allocator, model.name);
        if (result.found_existing) return error.DuplicateGatewayModel;
        result.value_ptr.* = model;
    }

    // Grant one compiled MCP server to this gateway snapshot. The `CompiledMcp`
    // pointer is borrowed from the catalog generation retained by
    // `catalog_handle`; `AssetSet.deinit` frees only the map, never the mcp.
    pub fn addMcp(self: *VirtualGateway, mcp: *const catalog_mod.CompiledMcp) !void {
        if (self.published.load(.acquire)) return error.VirtualGatewayPublished;
        if (self.assets.mcps.count() >= max_mcps_per_gateway) return error.TooManyGatewayMcps;
        const result = try self.assets.mcps.getOrPut(self.allocator, mcp.name);
        if (result.found_existing) return error.DuplicateGatewayMcp;
        result.value_ptr.* = mcp;
    }

    pub fn addCredential(self: *VirtualGateway, id: []const u8, name: []const u8) !void {
        if (self.published.load(.acquire)) return error.VirtualGatewayPublished;
        if (self.credentials.count() >= max_credentials_per_gateway) return error.TooManyGatewayCredentials;
        try validateText(id, max_id_bytes);
        try validateText(name, max_name_bytes);
        const owned_id = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(owned_id);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const result = try self.credentials.getOrPut(self.allocator, owned_id);
        if (result.found_existing) return error.DuplicateGatewayCredential;
        result.value_ptr.* = .{ .id = owned_id, .name = owned_name };
    }

    pub fn resolveModel(self: *const VirtualGateway, name: []const u8) ?*const catalog_mod.CompiledModel {
        return self.assets.models.get(name);
    }

    pub fn resolveMcp(self: *const VirtualGateway, name: []const u8) ?*const catalog_mod.CompiledMcp {
        return self.assets.mcps.get(name);
    }

    pub fn hasCredential(self: *const VirtualGateway, credential_id: []const u8) bool {
        return self.credentials.contains(credential_id);
    }

    pub fn deinit(self: *VirtualGateway) void {
        self.release();
    }

    fn retain(self: *VirtualGateway) void {
        const previous = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(previous > 0 and previous < std.math.maxInt(usize));
    }

    fn release(self: *VirtualGateway) void {
        const previous = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous > 0);
        if (previous != 1) return;
        var credential_it = self.credentials.iterator();
        while (credential_it.next()) |entry| entry.value_ptr.deinit(self.allocator);
        self.credentials.deinit(self.allocator);
        self.assets.deinit(self.allocator);
        self.catalog_handle.deinit();
        self.allocator.free(self.name);
        self.allocator.free(self.id);
        self.allocator.destroy(self);
    }
};

pub const Handle = struct {
    gateway: *const VirtualGateway,

    pub fn deinit(self: Handle) void {
        @constCast(self.gateway).release();
    }

    pub fn resolveModel(self: Handle, name: []const u8) ?*const catalog_mod.CompiledModel {
        return self.gateway.resolveModel(name);
    }

    pub fn resolveMcp(self: Handle, name: []const u8) ?*const catalog_mod.CompiledMcp {
        return self.gateway.resolveMcp(name);
    }
};

pub const AuthSnapshot = struct {
    allocator: std.mem.Allocator,
    generation: u64,
    references: std.atomic.Value(usize) = .init(1),
    gateways: std.StringHashMapUnmanaged(*VirtualGateway) = .empty,

    fn create(allocator: std.mem.Allocator, generation: u64, gateways: []const *VirtualGateway) !*AuthSnapshot {
        const snapshot = try allocator.create(AuthSnapshot);
        snapshot.* = .{ .allocator = allocator, .generation = generation };
        errdefer allocator.destroy(snapshot);
        try snapshot.gateways.ensureTotalCapacity(allocator, @intCast(gateways.len));
        errdefer {
            var retained = snapshot.gateways.valueIterator();
            while (retained.next()) |gateway| gateway.*.release();
            snapshot.gateways.deinit(allocator);
        }
        for (gateways) |gateway| {
            if (snapshot.gateways.contains(gateway.id)) return error.DuplicateVirtualGateway;
            gateway.retain();
            snapshot.gateways.putAssumeCapacity(gateway.id, gateway);
        }
        return snapshot;
    }

    fn retain(self: *AuthSnapshot) void {
        const previous = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(previous > 0 and previous < std.math.maxInt(usize));
    }

    fn release(self: *AuthSnapshot) void {
        const previous = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous > 0);
        if (previous != 1) return;
        var values = self.gateways.valueIterator();
        while (values.next()) |gateway| gateway.*.release();
        self.gateways.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn authenticate(self: *const AuthSnapshot, gateway_id: []const u8, credential_id: []const u8) ?Handle {
        const gateway = self.gateways.get(gateway_id) orelse return null;
        if (!gateway.hasCredential(credential_id)) return null;
        gateway.retain();
        return .{ .gateway = gateway };
    }
};

pub const AuthSlot = struct {
    current: ?*AuthSnapshot,
    pending: std.atomic.Value(?*AuthSnapshot) = .init(null),
    adopted_generation: std.atomic.Value(u64),

    fn init(snapshot: *AuthSnapshot) AuthSlot {
        snapshot.retain();
        return .{ .current = snapshot, .adopted_generation = .init(snapshot.generation) };
    }

    pub fn authenticate(self: *const AuthSlot, gateway_id: []const u8, credential_id: []const u8) ?Handle {
        return self.current.?.authenticate(gateway_id, credential_id);
    }

    pub fn adoptPending(self: *AuthSlot) bool {
        const next = self.pending.swap(null, .acq_rel) orelse return false;
        const old = self.current;
        self.current = next;
        self.adopted_generation.store(next.generation, .release);
        if (old) |snapshot| snapshot.release();
        return true;
    }

    fn deinit(self: *AuthSlot) void {
        if (self.pending.swap(null, .acq_rel)) |pending| pending.release();
        if (self.current) |current| current.release();
        self.current = null;
    }
};

pub const AuthPublisher = struct {
    allocator: std.mem.Allocator,
    slots: []AuthSlot,
    wake_fds: []i32,
    lock: std.Io.Mutex = .init,
    next_generation: u64 = 2,

    pub fn create(allocator: std.mem.Allocator, registry: *Registry, shard_count: usize) !*AuthPublisher {
        var gateways: [max_gateways]*VirtualGateway = undefined;
        const count = registry.copyGatewayPointers(&gateways);
        const initial = try AuthSnapshot.create(allocator, 1, gateways[0..count]);
        defer initial.release();
        const publisher = try allocator.create(AuthPublisher);
        errdefer allocator.destroy(publisher);
        const slots = try allocator.alloc(AuthSlot, shard_count);
        errdefer allocator.free(slots);
        const wake_fds = try allocator.alloc(i32, shard_count);
        errdefer allocator.free(wake_fds);
        @memset(wake_fds, -1);
        for (slots) |*auth_slot| auth_slot.* = AuthSlot.init(initial);
        publisher.* = .{ .allocator = allocator, .slots = slots, .wake_fds = wake_fds };
        registry.auth_publisher = publisher;
        return publisher;
    }

    pub fn destroy(self: *AuthPublisher) void {
        for (self.slots) |*auth_slot| auth_slot.deinit();
        self.allocator.free(self.wake_fds);
        self.allocator.free(self.slots);
        self.allocator.destroy(self);
    }

    pub fn slot(self: *AuthPublisher, index: usize) *AuthSlot {
        return &self.slots[index];
    }

    pub fn attachWake(self: *AuthPublisher, index: usize, fd: i32) void {
        std.Io.Threaded.mutexLock(&self.lock);
        defer std.Io.Threaded.mutexUnlock(&self.lock);
        self.wake_fds[index] = fd;
        if (self.slots[index].pending.load(.acquire) != null) wake(fd);
    }

    pub fn detachWakes(self: *AuthPublisher) void {
        std.Io.Threaded.mutexLock(&self.lock);
        defer std.Io.Threaded.mutexUnlock(&self.lock);
        @memset(self.wake_fds, -1);
    }

    fn build(self: *AuthPublisher, gateways: []const *VirtualGateway) !*AuthSnapshot {
        const generation = self.next_generation;
        if (generation == 0) return error.AuthGenerationExhausted;
        const snapshot = try AuthSnapshot.create(self.allocator, generation, gateways);
        self.next_generation +%= 1;
        return snapshot;
    }

    fn publish(self: *AuthPublisher, snapshot: *AuthSnapshot) void {
        std.Io.Threaded.mutexLock(&self.lock);
        defer std.Io.Threaded.mutexUnlock(&self.lock);
        for (self.slots, self.wake_fds) |*auth_slot, fd| {
            snapshot.retain();
            if (auth_slot.pending.swap(snapshot, .acq_rel)) |superseded| superseded.release();
            if (fd >= 0) wake(fd);
        }
    }
};

fn wake(fd: i32) void {
    var value: u64 = 1;
    _ = linux.write(fd, std.mem.asBytes(&value).ptr, @sizeOf(u64));
}

// One published (or installable) gateway alongside its installation state. The
// runtime synchronizer builds these from a snapshot; the registry adopts them.
pub const GatewayBuild = struct {
    gateway: *VirtualGateway,
    installed: bool = false,
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    gateways: std.StringHashMapUnmanaged(*VirtualGateway) = .empty,
    auth_publisher: ?*AuthPublisher = null,

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Registry) void {
        var it = self.gateways.iterator();
        while (it.next()) |entry| entry.value_ptr.*.release();
        self.gateways.deinit(self.allocator);
        self.* = init(self.allocator);
    }

    pub const PreparedInstall = struct {
        gateway: *VirtualGateway,
        auth_snapshot: ?*AuthSnapshot,

        pub fn deinit(self: *PreparedInstall) void {
            if (self.auth_snapshot) |snapshot| snapshot.release();
            self.auth_snapshot = null;
        }
    };

    pub const PreparedRemove = struct {
        gateway_id: []const u8,
        auth_snapshot: ?*AuthSnapshot,

        pub fn deinit(self: *PreparedRemove) void {
            if (self.auth_snapshot) |snapshot| snapshot.release();
            self.auth_snapshot = null;
        }
    };

    pub const PreparedReplaceAll = struct {
        allocator: std.mem.Allocator,
        next_map: std.StringHashMapUnmanaged(*VirtualGateway),
        auth_snapshot: ?*AuthSnapshot,

        pub fn deinit(self: *PreparedReplaceAll) void {
            if (self.auth_snapshot) |snapshot| snapshot.release();
            self.auth_snapshot = null;
            self.next_map.deinit(self.allocator);
            self.next_map = .empty;
        }
    };

    // Compatibility convenience for startup/tests. Control mutations use the
    // explicit prepare/apply pair so commit is followed only by infallible work.
    pub fn install(self: *Registry, gateway: *VirtualGateway) !void {
        var prepared = try self.prepareInstall(gateway);
        defer prepared.deinit();
        self.applyInstall(&prepared);
    }

    pub fn prepareInstall(self: *Registry, gateway: *VirtualGateway) !PreparedInstall {
        if (gateway.published.load(.acquire)) return error.VirtualGatewayPublished;
        const auth_snapshot = try self.buildAuthWithReplacement(gateway);
        std.Io.Threaded.mutexLock(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        if (!self.gateways.contains(gateway.id)) {
            if (self.gateways.count() >= max_gateways) {
                if (auth_snapshot) |snapshot| snapshot.release();
                return error.TooManyVirtualGateways;
            }
            self.gateways.ensureUnusedCapacity(self.allocator, 1) catch |err| {
                if (auth_snapshot) |snapshot| snapshot.release();
                return err;
            };
        }
        return .{ .gateway = gateway, .auth_snapshot = auth_snapshot };
    }

    pub fn applyInstall(self: *Registry, prepared: *PreparedInstall) void {
        const gateway = prepared.gateway;
        var replaced: ?*VirtualGateway = null;
        std.Io.Threaded.mutexLock(&self.mutex);
        if (self.gateways.fetchRemove(gateway.id)) |entry| replaced = entry.value;
        gateway.published.store(true, .release);
        self.gateways.putAssumeCapacity(gateway.id, gateway);
        std.Io.Threaded.mutexUnlock(&self.mutex);
        if (replaced) |old| old.release();
        if (prepared.auth_snapshot) |snapshot| self.auth_publisher.?.publish(snapshot);
    }

    pub fn ensureCapacityForNewGateways(self: *Registry, additional: usize) !void {
        std.Io.Threaded.mutexLock(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        if (additional > max_gateways - self.gateways.count()) return error.TooManyVirtualGateways;
        try self.gateways.ensureUnusedCapacity(self.allocator, @intCast(additional));
    }

    fn copyGatewayPointers(self: *Registry, output: *[max_gateways]*VirtualGateway) usize {
        std.Io.Threaded.mutexLock(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        var gateway_count: usize = 0;
        var values = self.gateways.valueIterator();
        while (values.next()) |gateway| {
            output[gateway_count] = gateway.*;
            gateway_count += 1;
        }
        return gateway_count;
    }

    pub fn publishAuth(self: *Registry) !void {
        const publisher = self.auth_publisher orelse return;
        var gateways: [max_gateways]*VirtualGateway = undefined;
        const gateway_count = self.copyGatewayPointers(&gateways);
        const snapshot = try publisher.build(gateways[0..gateway_count]);
        defer snapshot.release();
        publisher.publish(snapshot);
    }

    fn buildAuthWithReplacement(self: *Registry, replacement: *VirtualGateway) !?*AuthSnapshot {
        const publisher = self.auth_publisher orelse return null;
        var gateways: [max_gateways]*VirtualGateway = undefined;
        var gateway_count = self.copyGatewayPointers(&gateways);
        var found = false;
        for (gateways[0..gateway_count]) |*candidate| {
            if (!std.mem.eql(u8, candidate.*.id, replacement.id)) continue;
            candidate.* = replacement;
            found = true;
            break;
        }
        if (!found) {
            if (gateway_count >= max_gateways) return error.TooManyVirtualGateways;
            gateways[gateway_count] = replacement;
            gateway_count += 1;
        }
        return try publisher.build(gateways[0..gateway_count]);
    }

    fn buildAuthWithout(self: *Registry, removed_id: []const u8) !?*AuthSnapshot {
        const publisher = self.auth_publisher orelse return null;
        var current: [max_gateways]*VirtualGateway = undefined;
        const current_count = self.copyGatewayPointers(&current);
        var next: [max_gateways]*VirtualGateway = undefined;
        var next_count: usize = 0;
        for (current[0..current_count]) |gateway| {
            if (std.mem.eql(u8, gateway.id, removed_id)) continue;
            next[next_count] = gateway;
            next_count += 1;
        }
        return try publisher.build(next[0..next_count]);
    }

    // Atomically replace the entire registry with `gateways`. On success the
    // registry owns every gateway; on error none are installed and the caller
    // retains ownership. All gateways must be unpublished and have distinct
    // ids. Retired gateways are released after the lock so in-flight request
    // snapshots keep them alive through their refcount.
    pub fn replaceAll(self: *Registry, gateways: []*VirtualGateway) !void {
        var prepared = try self.prepareReplaceAll(gateways);
        defer prepared.deinit();
        self.applyReplaceAll(&prepared, gateways);
    }

    pub fn prepareReplaceAll(self: *Registry, gateways: []*VirtualGateway) !PreparedReplaceAll {
        if (gateways.len > max_gateways) return error.TooManyVirtualGateways;
        const auth_snapshot = if (self.auth_publisher) |publisher| try publisher.build(gateways) else null;
        errdefer if (auth_snapshot) |snapshot| snapshot.release();
        var next_map: std.StringHashMapUnmanaged(*VirtualGateway) = .empty;
        errdefer next_map.deinit(self.allocator);
        try next_map.ensureTotalCapacity(self.allocator, @intCast(gateways.len));
        for (gateways) |gateway| {
            if (gateway.published.load(.acquire)) return error.VirtualGatewayPublished;
            if (next_map.contains(gateway.id)) return error.DuplicateVirtualGateway;
            next_map.putAssumeCapacity(gateway.id, gateway);
        }
        return .{ .allocator = self.allocator, .next_map = next_map, .auth_snapshot = auth_snapshot };
    }

    pub fn applyReplaceAll(self: *Registry, prepared: *PreparedReplaceAll, gateways: []*VirtualGateway) void {
        std.Io.Threaded.mutexLock(&self.mutex);
        var locked = true;
        defer if (locked) std.Io.Threaded.mutexUnlock(&self.mutex);
        var old: [max_gateways]*VirtualGateway = undefined;
        var old_count: usize = 0;
        var iterator = self.gateways.valueIterator();
        while (iterator.next()) |entry| {
            old[old_count] = entry.*;
            old_count += 1;
        }
        for (gateways) |gateway| gateway.published.store(true, .release);
        const old_map = self.gateways;
        self.gateways = prepared.next_map;
        prepared.next_map = .empty;
        std.Io.Threaded.mutexUnlock(&self.mutex);
        locked = false;
        var doomed_map = old_map;
        doomed_map.deinit(self.allocator);
        for (old[0..old_count]) |gateway| gateway.release();
        if (prepared.auth_snapshot) |snapshot| self.auth_publisher.?.publish(snapshot);
    }

    pub fn prepareRemove(self: *Registry, gateway_id: []const u8) !PreparedRemove {
        return .{ .gateway_id = gateway_id, .auth_snapshot = try self.buildAuthWithout(gateway_id) };
    }

    pub fn applyRemove(self: *Registry, prepared: *PreparedRemove) bool {
        std.Io.Threaded.mutexLock(&self.mutex);
        const removed = self.gateways.fetchRemove(prepared.gateway_id);
        std.Io.Threaded.mutexUnlock(&self.mutex);
        if (removed) |entry| {
            entry.value.release();
            if (prepared.auth_snapshot) |snapshot| self.auth_publisher.?.publish(snapshot);
            return true;
        }
        return false;
    }

    pub fn remove(self: *Registry, gateway_id: []const u8) bool {
        var prepared = self.prepareRemove(gateway_id) catch return false;
        defer prepared.deinit();
        return self.applyRemove(&prepared);
    }

    pub fn authenticate(self: *Registry, gateway_id: []const u8, credential_id: []const u8) ?Handle {
        std.Io.Threaded.mutexLock(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        const gateway = self.gateways.get(gateway_id) orelse return null;
        if (!gateway.hasCredential(credential_id)) return null;
        gateway.retain();
        return .{ .gateway = gateway };
    }

    pub fn acquire(self: *Registry, gateway_id: []const u8) ?Handle {
        std.Io.Threaded.mutexLock(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        const gateway = self.gateways.get(gateway_id) orelse return null;
        gateway.retain();
        return .{ .gateway = gateway };
    }

    pub fn count(self: *Registry) usize {
        std.Io.Threaded.mutexLock(&self.mutex);
        defer std.Io.Threaded.mutexUnlock(&self.mutex);
        return self.gateways.count();
    }
};

fn validateText(value: []const u8, max_bytes: usize) !void {
    if (value.len == 0 or value.len > max_bytes) return error.InvalidVirtualGatewayField;
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidVirtualGatewayField;
    for (value) |byte| if (std.ascii.isControl(byte)) return error.InvalidVirtualGatewayField;
}

test "registry replaces one gateway and retains acquired snapshots" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    const first = try VirtualGateway.create(std.testing.allocator, "gateway-1", "First");
    try first.addCredential("credential-1", "CI");
    try registry.install(first);

    const old_handle = registry.authenticate("gateway-1", "credential-1").?;
    defer old_handle.deinit();
    const second = try VirtualGateway.create(std.testing.allocator, "gateway-1", "Second");
    try second.addCredential("credential-2", "Local");
    try registry.install(second);

    try std.testing.expect(registry.authenticate("gateway-1", "credential-1") == null);
    const current = registry.authenticate("gateway-1", "credential-2").?;
    defer current.deinit();
    try std.testing.expectEqualStrings("First", old_handle.gateway.name);
    try std.testing.expectEqualStrings("Second", current.gateway.name);
}

test "published gateways reject mutation" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    const gateway = try VirtualGateway.create(std.testing.allocator, "gateway", "Gateway");
    try registry.install(gateway);
    try std.testing.expectError(error.VirtualGatewayPublished, gateway.addCredential("credential", "Credential"));
}

test "gateway grants and resolves mcp assets with per-gateway scoping" {
    const builder = try catalog_mod.CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.addMcp(.{
        .name = "alpha",
        .upstream_url = "http://127.0.0.1:18080/mcp",
        .auth_header_line = "authorization: Bearer benchmark-only",
    });
    try builder.addMcp(.{
        .name = "beta",
        .upstream_url = "http://127.0.0.1:18081/mcp",
        .auth_header_line = "",
    });
    const catalog = try builder.finish();
    defer catalog.destroy();

    const gateway = try VirtualGateway.create(std.testing.allocator, "mcp-gateway", "MCP Gateway");
    errdefer gateway.deinit();
    try gateway.addMcp(catalog.resolveMcp("alpha").?);
    try std.testing.expect(gateway.resolveMcp("alpha") == catalog.resolveMcp("alpha"));
    try std.testing.expect(gateway.resolveMcp("beta") == null);
    // Duplicate grant is rejected.
    try std.testing.expectError(error.DuplicateGatewayMcp, gateway.addMcp(catalog.resolveMcp("alpha").?));
    // The handle exposes the same scoped resolution.
    const handle = Handle{ .gateway = gateway };
    try std.testing.expect(handle.resolveMcp("alpha") == catalog.resolveMcp("alpha"));
    try std.testing.expect(handle.resolveMcp("beta") == null);

    // A published gateway rejects further grants; the registry owns the
    // gateway once installed, so no `gateway.deinit()` runs after install.
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.install(gateway);
    try std.testing.expectError(error.VirtualGatewayPublished, gateway.addMcp(catalog.resolveMcp("beta").?));
}

test "gateway rejects mcp grants beyond the per-gateway bound" {
    // The total catalog cap (`catalog_mod.max_mcp_servers`) is equal to the
    // per-gateway grant cap, so a compiled catalog can no longer hold 4097
    // servers. Grant the full catalog, then exercise
    // the per-gateway backstop with a locally constructed CompiledMcp.
    const builder = try catalog_mod.CatalogBuilder.init(std.testing.allocator);
    defer builder.deinit();
    for (0..catalog_mod.max_mcp_servers) |index| {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "mcp-{}", .{index});
        try builder.addMcp(.{
            .name = name,
            .upstream_url = "http://127.0.0.1/mcp",
            .auth_header_line = "",
        });
    }
    const catalog = try builder.finish();
    defer catalog.destroy();
    const gateway = try VirtualGateway.create(std.testing.allocator, "mcp-limit", "MCP Limit");
    defer gateway.deinit();
    for (catalog.mcps()) |*mcp| try gateway.addMcp(mcp);
    try std.testing.expectEqual(@as(usize, catalog_mod.max_mcp_servers), gateway.assets.mcps.count());
    const local_mcp = catalog_mod.CompiledMcp{
        .name = "overflow",
        .upstream_url = "http://127.0.0.1/mcp",
        .auth_header_line = "",
    };
    try std.testing.expectError(error.TooManyGatewayMcps, gateway.addMcp(&local_mcp));
}

test "registry replaceAll atomically swaps the full gateway set" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    const first = try VirtualGateway.create(std.testing.allocator, "gateway-1", "First");
    try first.addCredential("credential-1", "CI");
    try registry.install(first);
    const kept = try VirtualGateway.create(std.testing.allocator, "gateway-2", "Kept");
    try registry.install(kept);

    const replacement = try VirtualGateway.create(std.testing.allocator, "gateway-1", "Replacement");
    try replacement.addCredential("credential-2", "Local");
    const newcomer = try VirtualGateway.create(std.testing.allocator, "gateway-3", "New");
    var gateways = [_]*VirtualGateway{ replacement, newcomer };
    try registry.replaceAll(&gateways);

    try std.testing.expectEqual(@as(usize, 2), registry.count());
    try std.testing.expect(registry.authenticate("gateway-1", "credential-1") == null);
    const authenticated = registry.authenticate("gateway-1", "credential-2").?;
    authenticated.deinit();
    const current = registry.acquire("gateway-1").?;
    defer current.deinit();
    try std.testing.expectEqualStrings("Replacement", current.gateway.name);
    try std.testing.expect(registry.acquire("gateway-2") == null);
    const new_handle = registry.acquire("gateway-3").?;
    new_handle.deinit();
}

test "registry replaceAll fails without installing any gateway" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    const existing = try VirtualGateway.create(std.testing.allocator, "gateway-1", "Existing");
    try registry.install(existing);
    const published = try VirtualGateway.create(std.testing.allocator, "gateway-2", "Published");
    try registry.install(published);

    var gateways = [_]*VirtualGateway{published};
    try std.testing.expectError(error.VirtualGatewayPublished, registry.replaceAll(&gateways));
    try std.testing.expectEqual(@as(usize, 2), registry.count());
    const handle = registry.acquire("gateway-1").?;
    handle.deinit();
}

test "shard auth slots adopt revocation and replace superseded pending snapshots" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    const initial = try VirtualGateway.create(std.testing.allocator, "gateway", "Initial");
    try initial.addCredential("old", "Old");
    try registry.install(initial);
    const publisher = try AuthPublisher.create(std.testing.allocator, &registry, 2);
    defer publisher.destroy();

    const before = publisher.slot(0).authenticate("gateway", "old").?;
    before.deinit();
    const replacement = try VirtualGateway.create(std.testing.allocator, "gateway", "Replacement");
    try replacement.addCredential("new", "New");
    try registry.install(replacement);

    // Publication is asynchronous: old current remains usable until adoption.
    const pre_adoption = publisher.slot(0).authenticate("gateway", "old").?;
    pre_adoption.deinit();
    try std.testing.expect(publisher.slot(0).adoptPending());
    try std.testing.expect(publisher.slot(0).authenticate("gateway", "old") == null);
    const current = publisher.slot(0).authenticate("gateway", "new").?;
    current.deinit();

    const third = try VirtualGateway.create(std.testing.allocator, "gateway", "Third");
    try third.addCredential("third", "Third");
    try registry.install(third);
    const fourth = try VirtualGateway.create(std.testing.allocator, "gateway", "Fourth");
    try fourth.addCredential("fourth", "Fourth");
    try registry.install(fourth);
    try std.testing.expect(publisher.slot(1).adoptPending());
    try std.testing.expect(publisher.slot(1).authenticate("gateway", "third") == null);
    const newest = publisher.slot(1).authenticate("gateway", "fourth").?;
    newest.deinit();
}

test "prepared deletion remains authoritative when the shard wake fails" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    const gateway = try VirtualGateway.create(std.testing.allocator, "gateway", "Gateway");
    try gateway.addCredential("credential", "Credential");
    try registry.install(gateway);
    const publisher = try AuthPublisher.create(std.testing.allocator, &registry, 1);
    defer publisher.destroy();
    // A positive but invalid descriptor makes wake(2) fail. Publication must
    // still leave the pending snapshot authoritative for loop-top adoption.
    publisher.attachWake(0, std.math.maxInt(i32));

    var prepared = try registry.prepareRemove("gateway");
    defer prepared.deinit();
    try std.testing.expect(registry.applyRemove(&prepared));
    try std.testing.expectEqual(@as(usize, 0), registry.count());
    try std.testing.expect(publisher.slot(0).adoptPending());
    try std.testing.expect(publisher.slot(0).authenticate("gateway", "credential") == null);
}

test "auth allocation failure is rejected before a prepared install" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    const existing = try VirtualGateway.create(std.testing.allocator, "gateway", "Existing");
    try registry.install(existing);
    const publisher = try AuthPublisher.create(std.testing.allocator, &registry, 1);
    defer publisher.destroy();

    const replacement = try VirtualGateway.create(std.testing.allocator, "gateway", "Replacement");
    defer replacement.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    publisher.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, registry.prepareInstall(replacement));
    publisher.allocator = std.testing.allocator;

    const current = registry.acquire("gateway").?;
    defer current.deinit();
    try std.testing.expectEqualStrings("Existing", current.gateway.name);
}
