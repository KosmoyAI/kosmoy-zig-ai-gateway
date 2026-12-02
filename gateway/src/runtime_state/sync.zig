const std = @import("std");
const catalog_mod = @import("kosmoy-gateway-catalog");
const generations = @import("catalog.zig");
const registry_mod = @import("registry.zig");

// The publish/install contract for catalogue changes.
//
// The runtime synchronizer (`runtime_remote`) compiles a complete candidate
// catalogue and every gateway candidate from an authenticated control-plane
// snapshot, validates all of it, and then calls `publishAndInstall` — the
// single place that swaps the in-memory representations. The control plane
// remains the source of truth: a candidate is installed only after it compiled
// and validated completely, so memory never serves partially validated state.
// Each previous generation is reclaimed after its own final
// manager/gateway/request reference releases.

pub const PreparedPublication = struct {
    allocator: std.mem.Allocator,
    gateways: []*registry_mod.VirtualGateway,
    registry: registry_mod.Registry.PreparedReplaceAll,

    pub fn deinit(self: *PreparedPublication) void {
        self.registry.deinit();
        self.allocator.free(self.gateways);
        self.gateways = &.{};
    }
};

pub fn preparePublishAndInstall(
    allocator: std.mem.Allocator,
    registry: *registry_mod.Registry,
    builds: []registry_mod.GatewayBuild,
) !PreparedPublication {
    const gateways = try allocator.alloc(*registry_mod.VirtualGateway, builds.len);
    errdefer allocator.free(gateways);
    for (builds, 0..) |build, index| gateways[index] = build.gateway;
    return .{
        .allocator = allocator,
        .gateways = gateways,
        .registry = try registry.prepareReplaceAll(gateways),
    };
}

// Allocation-free and infallible. Call only after the whole candidate
// validated; every fallible map/auth-snapshot allocation happened in prepare.
pub fn applyPublishAndInstall(
    manager: *generations.RuntimeManager,
    registry: *registry_mod.Registry,
    staged: *generations.RuntimeHandle,
    builds: []registry_mod.GatewayBuild,
    prepared: *PreparedPublication,
) void {
    registry.applyReplaceAll(&prepared.registry, prepared.gateways);
    for (builds) |*build| build.installed = true;
    manager.publish(staged);
}

pub fn publishAndInstall(
    allocator: std.mem.Allocator,
    manager: *generations.RuntimeManager,
    registry: *registry_mod.Registry,
    staged: *generations.RuntimeHandle,
    builds: []registry_mod.GatewayBuild,
) !void {
    var prepared = try preparePublishAndInstall(allocator, registry, builds);
    defer prepared.deinit();
    applyPublishAndInstall(manager, registry, staged, builds, &prepared);
}

test "publish and install swaps the registry and publishes the catalog" {
    const allocator = std.testing.allocator;
    const initial = try catalog_mod.initFixture(allocator);
    const manager = try generations.RuntimeManager.init(allocator, initial);
    defer manager.destroy();

    var registry = registry_mod.Registry.init(allocator);
    defer registry.deinit();

    const next = try catalog_mod.initFixture(allocator);
    var staged = try manager.stage(next);
    defer staged.deinit();
    var builds = [_]registry_mod.GatewayBuild{};
    try publishAndInstall(allocator, manager, &registry, &staged, &builds);
    try std.testing.expect(manager.current() == next);
}

test "prepared publication leaves active state unchanged until apply" {
    const allocator = std.testing.allocator;
    const initial = try catalog_mod.initFixture(allocator);
    const manager = try generations.RuntimeManager.init(allocator, initial);
    defer manager.destroy();
    var registry = registry_mod.Registry.init(allocator);
    defer registry.deinit();

    const next = try catalog_mod.initFixture(allocator);
    var staged = try manager.stage(next);
    defer staged.deinit();
    const gateway = try registry_mod.VirtualGateway.create(allocator, "next", "Next");
    gateway.catalog_handle = staged.clone();
    var builds = [_]registry_mod.GatewayBuild{.{ .gateway = gateway }};
    defer for (&builds) |build| if (!build.installed) build.gateway.deinit();

    var prepared = try preparePublishAndInstall(allocator, &registry, &builds);
    defer prepared.deinit();
    try std.testing.expect(manager.current() == initial);
    try std.testing.expectEqual(@as(usize, 0), registry.count());

    applyPublishAndInstall(manager, &registry, &staged, &builds, &prepared);
    try std.testing.expect(manager.current() == next);
    try std.testing.expectEqual(@as(usize, 1), registry.count());
}
