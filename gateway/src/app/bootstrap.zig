const std = @import("std");
const app_config = @import("config.zig");
const remote = @import("kosmoy-gateway-runtime-remote");

pub const LoadedRuntime = remote.LoadedRuntime;

/// The runtime snapshot source selected by configuration: a local file in
/// standalone mode, otherwise the control plane's snapshot endpoint.
pub fn runtimeSource(config: app_config.Config) remote.Source {
    if (config.runtime.snapshot_file) |path| return .{ .file = path };
    return .{ .remote = .{
        .snapshot_url = config.runtime.snapshot_url.?,
        .events_url = config.runtime.events_url.?,
        .token = config.runtime.sync_token.?,
    } };
}

pub fn loadRuntime(allocator: std.mem.Allocator, config: app_config.Config) !LoadedRuntime {
    return remote.loadWhenAvailable(allocator, runtimeSource(config));
}
