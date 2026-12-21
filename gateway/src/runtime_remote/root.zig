const std = @import("std");
const linux = std.os.linux;
const catalog_mod = @import("kosmoy-gateway-catalog");
const platform = @import("kosmoy-gateway-platform");
const provider = @import("kosmoy-gateway-provider");
const runtime_state = @import("kosmoy-gateway-runtime-state");
const sys = platform.linux;

const c = @cImport({
    @cInclude("curl/curl.h");
});

pub const max_snapshot_bytes = 256 * 1024 * 1024;
const startup_retry_base_ns = std.time.ns_per_s;
const startup_retry_cap_ns = 30 * std.time.ns_per_s;

const Provider = struct {
    id: []const u8,
    name: []const u8,
    kind: []const u8,
    config: std.json.Value,
};

const ModelRemote = struct {
    id: []const u8,
    provider_account_id: []const u8,
    upstream_model: []const u8,
    position: u16,
    api_surface: []const u8,
    usage_dialect: []const u8,
    pricing_calculator: []const u8,
};

const EvaluatorKind = enum { priority, quota_fallback, latency };
const Evaluator = struct {
    kind: EvaluatorKind,
    probe_after_seconds: ?u32 = null,
};

const Model = struct {
    id: []const u8,
    name: []const u8,
    remotes: []const ModelRemote,
    evaluator: ?Evaluator = null,
};

const McpServer = struct {
    id: []const u8,
    name: []const u8,
    upstream_url: []const u8,
    header: ?[]const u8 = null,
};

const Credential = struct {
    id: []const u8,
    token_subject: []const u8,
};

const Gateway = struct {
    id: []const u8,
    name: []const u8,
    model_ids: []const []const u8,
    mcp_server_ids: []const []const u8,
    credentials: []const Credential,
};

const Snapshot = struct {
    schema_version: u8,
    revision: i64,
    providers: []const Provider,
    models: []const Model,
    mcp_servers: []const McpServer,
    gateways: []const Gateway,
};

const SchemaProbe = struct { schema_version: u8 };

const RuntimeEvent = struct { revision: i64 };

/// Where the runtime snapshot comes from: the control plane's authenticated
/// internal endpoint, or a local JSON file with the same schema (standalone
/// mode). Both feed the same validation, compilation and publication path.
pub const Source = union(enum) {
    remote: Remote,
    file: []const u8,

    pub const Remote = struct {
        snapshot_url: []const u8,
        events_url: []const u8,
        token: []const u8,
    };

    fn dupe(self: Source, allocator: std.mem.Allocator) !Source {
        switch (self) {
            .file => |path| return .{ .file = try allocator.dupe(u8, path) },
            .remote => |remote| {
                const snapshot_url = try allocator.dupe(u8, remote.snapshot_url);
                errdefer allocator.free(snapshot_url);
                const events_url = try allocator.dupe(u8, remote.events_url);
                errdefer allocator.free(events_url);
                return .{ .remote = .{ .snapshot_url = snapshot_url, .events_url = events_url, .token = try allocator.dupe(u8, remote.token) } };
            },
        }
    }

    fn free(self: Source, allocator: std.mem.Allocator) void {
        switch (self) {
            .file => |path| allocator.free(path),
            .remote => |remote| {
                allocator.free(remote.token);
                allocator.free(remote.events_url);
                allocator.free(remote.snapshot_url);
            },
        }
    }
};

/// Identity of one version of a snapshot file. A change in any field (an
/// atomic rename replaces the inode) makes the synchronizer re-read the file.
pub const FileStamp = struct {
    inode: u64,
    size: u64,
    mtime_sec: i64,
    mtime_nsec: u32,
    ctime_sec: i64,
    ctime_nsec: u32,
};

pub const LoadedRuntime = struct {
    allocator: std.mem.Allocator,
    manager: *runtime_state.RuntimeManager,
    gateways: *runtime_state.Registry,
    model_statuses: *catalog_mod.ModelStatusRegistry,
    revision: i64,
    // Stamp of the snapshot file this runtime was built from; null for the
    // remote source.
    file_stamp: ?FileStamp = null,

    pub fn deinit(self: *LoadedRuntime) void {
        self.gateways.deinit();
        self.allocator.destroy(self.gateways);
        self.manager.destroy();
        self.model_statuses.deinit();
        self.allocator.destroy(self.model_statuses);
    }
};

const ResponseBuffer = struct {
    allocator: std.mem.Allocator,
    body: std.ArrayList(u8) = .empty,
    too_large: bool = false,

    fn deinit(self: *ResponseBuffer) void {
        self.body.deinit(self.allocator);
    }
};

fn writeCallback(data: [*c]u8, size: usize, count: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const response: *ResponseBuffer = @ptrCast(@alignCast(userdata orelse return 0));
    const length = std.math.mul(usize, size, count) catch return 0;
    if (length > max_snapshot_bytes -| response.body.items.len) {
        response.too_large = true;
        return 0;
    }
    response.body.appendSlice(response.allocator, data[0..length]) catch return 0;
    return length;
}

pub fn load(allocator: std.mem.Allocator, url: []const u8, token: []const u8) !LoadedRuntime {
    const body = try fetch(allocator, url, token);
    defer allocator.free(body);
    return decodeAndBuild(allocator, body);
}

/// Startup load. The remote source retries while the control plane is
/// unreachable; every other failure, and any failure of the file source, is
/// fatal so the gateway never serves without a complete runtime.
pub fn loadWhenAvailable(allocator: std.mem.Allocator, source: Source) !LoadedRuntime {
    return switch (source) {
        .remote => |remote| loadRemoteWhenAvailable(allocator, remote.snapshot_url, remote.token),
        .file => |path| loadFile(allocator, path),
    };
}

pub fn loadFile(allocator: std.mem.Allocator, path: []const u8) !LoadedRuntime {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const stamp = try fileStamp(path_z);
    const body = try readSnapshotFile(allocator, path_z);
    defer allocator.free(body);
    var loaded = try decodeAndBuild(allocator, body);
    loaded.file_stamp = stamp;
    return loaded;
}

fn fileStamp(path: [:0]const u8) !FileStamp {
    var stx: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path.ptr, 0, .{ .INO = true, .SIZE = true, .MTIME = true, .CTIME = true }, &stx);
    if (linux.errno(rc) != .SUCCESS) return error.RuntimeSnapshotFileUnreadable;
    return .{ .inode = stx.ino, .size = stx.size, .mtime_sec = stx.mtime.sec, .mtime_nsec = stx.mtime.nsec, .ctime_sec = stx.ctime.sec, .ctime_nsec = stx.ctime.nsec };
}

// Reads the whole file with raw syscalls (the project's Linux-first I/O
// idiom), bounded by the same limit as a remote snapshot response.
fn readSnapshotFile(allocator: std.mem.Allocator, path: [:0]const u8) ![]u8 {
    const rc = linux.openat(linux.AT.FDCWD, path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.RuntimeSnapshotFileUnreadable;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);

    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &chunk, chunk.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.RuntimeSnapshotFileUnreadable,
        }
        if (n == 0) break;
        if (n > max_snapshot_bytes - body.items.len) return error.RuntimeSnapshotTooLarge;
        try body.appendSlice(allocator, chunk[0..n]);
    }
    return body.toOwnedSlice(allocator);
}

fn loadRemoteWhenAvailable(allocator: std.mem.Allocator, url: []const u8, token: []const u8) !LoadedRuntime {
    var delay_ns: u64 = startup_retry_base_ns;
    while (true) {
        return load(allocator, url, token) catch |err| switch (err) {
            error.RuntimeSnapshotRequestFailed => {
                std.debug.print("runtime snapshot unavailable; retrying in {d} seconds\n", .{delay_ns / std.time.ns_per_s});
                var fds: [0]std.posix.pollfd = .{};
                _ = std.posix.poll(&fds, @intCast(delay_ns / std.time.ns_per_ms)) catch {};
                delay_ns = @min(delay_ns * 2, startup_retry_cap_ns);
                continue;
            },
            else => return err,
        };
    }
}

fn fetch(allocator: std.mem.Allocator, url: []const u8, token: []const u8) ![]u8 {
    return fetchWithTimeout(allocator, url, token, 30_000);
}

fn fetchWithTimeout(allocator: std.mem.Allocator, url: []const u8, token: []const u8, timeout_ms: c_long) ![]u8 {
    var response = ResponseBuffer{ .allocator = allocator };
    defer response.deinit();

    const easy = c.curl_easy_init() orelse return error.CurlEasyInitFailed;
    defer c.curl_easy_cleanup(easy);
    const url_z = try allocator.dupeZ(u8, url);
    defer allocator.free(url_z);
    const authorization = try std.fmt.allocPrintSentinel(allocator, "Authorization: Bearer {s}", .{token}, 0);
    defer allocator.free(authorization);

    var headers: ?*c.curl_slist = null;
    headers = c.curl_slist_append(headers, authorization.ptr) orelse return error.CurlHeaderAllocationFailed;
    headers = c.curl_slist_append(headers, "Accept: application/json") orelse return error.CurlHeaderAllocationFailed;
    defer c.curl_slist_free_all(headers);

    if (c.curl_easy_setopt(easy, c.CURLOPT_URL, url_z.ptr) != c.CURLE_OK) return error.CurlOptionFailed;
    if (c.curl_easy_setopt(easy, c.CURLOPT_HTTPHEADER, headers) != c.CURLE_OK) return error.CurlOptionFailed;
    if (c.curl_easy_setopt(easy, c.CURLOPT_WRITEFUNCTION, &writeCallback) != c.CURLE_OK) return error.CurlOptionFailed;
    if (c.curl_easy_setopt(easy, c.CURLOPT_WRITEDATA, &response) != c.CURLE_OK) return error.CurlOptionFailed;
    if (c.curl_easy_setopt(easy, c.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, 5_000)) != c.CURLE_OK) return error.CurlOptionFailed;
    if (c.curl_easy_setopt(easy, c.CURLOPT_TIMEOUT_MS, timeout_ms) != c.CURLE_OK) return error.CurlOptionFailed;
    if (c.curl_easy_setopt(easy, c.CURLOPT_NOSIGNAL, @as(c_long, 1)) != c.CURLE_OK) return error.CurlOptionFailed;

    const result = c.curl_easy_perform(easy);
    if (response.too_large) return error.RuntimeSnapshotTooLarge;
    if (result != c.CURLE_OK) return error.RuntimeSnapshotRequestFailed;
    var status_code: c_long = 0;
    if (c.curl_easy_getinfo(easy, c.CURLINFO_RESPONSE_CODE, &status_code) != c.CURLE_OK) return error.CurlInfoFailed;
    if (status_code != 200) return error.RuntimeSnapshotRejected;
    return response.body.toOwnedSlice(allocator);
}

fn decodeAndBuild(allocator: std.mem.Allocator, body: []const u8) !LoadedRuntime {
    var parsed = try parseSnapshot(allocator, body);
    defer parsed.deinit();
    return buildRuntime(allocator, parsed.value);
}

fn parseSnapshot(allocator: std.mem.Allocator, body: []const u8) !std.json.Parsed(Snapshot) {
    var probe = try std.json.parseFromSlice(SchemaProbe, allocator, body, .{ .ignore_unknown_fields = true });
    defer probe.deinit();
    if (probe.value.schema_version != 3) return error.UnsupportedRuntimeSnapshot;
    return std.json.parseFromSlice(Snapshot, allocator, body, .{ .ignore_unknown_fields = false });
}

fn buildRuntime(allocator: std.mem.Allocator, snapshot: Snapshot) !LoadedRuntime {
    try validateSnapshot(snapshot);

    const statuses = try allocator.create(catalog_mod.ModelStatusRegistry);
    statuses.* = catalog_mod.ModelStatusRegistry.init(allocator);
    errdefer {
        statuses.deinit();
        allocator.destroy(statuses);
    }
    const catalog = try buildCatalog(allocator, snapshot, statuses);
    const manager = try runtime_state.RuntimeManager.init(allocator, catalog);
    errdefer manager.destroy();
    const generation = manager.currentHandle();
    defer generation.deinit();
    const builds = try buildGateways(allocator, snapshot, generation);
    defer destroyBuilds(allocator, builds);
    const registry = try allocator.create(runtime_state.Registry);
    registry.* = runtime_state.Registry.init(allocator);
    errdefer {
        registry.deinit();
        allocator.destroy(registry);
    }
    try registry.ensureCapacityForNewGateways(builds.len);
    for (builds) |*build| {
        try registry.install(build.gateway);
        build.installed = true;
    }
    return .{ .allocator = allocator, .manager = manager, .gateways = registry, .model_statuses = statuses, .revision = snapshot.revision };
}

fn validateSnapshot(snapshot: Snapshot) !void {
    if (snapshot.schema_version != 3 or snapshot.revision <= 0) return error.UnsupportedRuntimeSnapshot;
    if (snapshot.providers.len > 4096 or snapshot.models.len > 4096 or snapshot.mcp_servers.len > 4096 or snapshot.gateways.len > 4096) return error.RuntimeSnapshotTooLarge;
    var total_remotes: usize = 0;
    for (snapshot.models) |model| {
        if (model.remotes.len == 0 or model.remotes.len > catalog_mod.max_model_remotes) return error.RuntimeSnapshotTooLarge;
        for (model.remotes) |remote| if (remote.position > catalog_mod.max_model_remote_position) return error.InvalidModelRemotePosition;
        total_remotes += model.remotes.len;
        if (total_remotes > catalog_mod.max_total_model_remotes) return error.RuntimeSnapshotTooLarge;
    }
}

fn buildCatalog(allocator: std.mem.Allocator, snapshot: Snapshot, statuses: *catalog_mod.ModelStatusRegistry) !*catalog_mod.Catalog {
    const builder = try catalog_mod.CatalogBuilder.initWithStatusRegistry(allocator, statuses);
    defer builder.deinit();
    for (snapshot.providers) |item| {
        const config_json = try std.json.Stringify.valueAlloc(allocator, item.config, .{});
        defer allocator.free(config_json);
        try builder.addProvider(try provider.buildAccount(allocator, item.id, item.kind, item.name, config_json));
    }
    for (snapshot.models) |item| {
        const evaluator: ?catalog_mod.ModelEvaluator = if (item.evaluator) |value| switch (value.kind) {
            .priority => if (value.probe_after_seconds == null) .priority else return error.InvalidModelEvaluator,
            .quota_fallback => .{ .quota_fallback = .{ .probe_after_seconds = value.probe_after_seconds orelse return error.InvalidModelEvaluator } },
            .latency => if (value.probe_after_seconds == null) .latency else return error.InvalidModelEvaluator,
        } else null;
        var remotes: [catalog_mod.max_model_remotes]catalog_mod.ModelRemoteRoute = undefined;
        for (item.remotes, 0..) |remote, index| remotes[index] = .{
            .id = remote.id,
            .provider_account_id = remote.provider_account_id,
            .upstream_model = remote.upstream_model,
            .position = remote.position,
            .api_surface = remote.api_surface,
            .usage_dialect = remote.usage_dialect,
            .pricing_calculator = remote.pricing_calculator,
        };
        try builder.addModel(.{ .name = item.name, .remotes = remotes[0..item.remotes.len], .evaluator = evaluator });
    }
    for (snapshot.mcp_servers) |item| {
        try builder.addMcp(.{
            .name = item.name,
            .upstream_url = item.upstream_url,
            .auth_header_line = item.header orelse "",
        });
    }
    return builder.finish();
}

fn buildGateways(allocator: std.mem.Allocator, snapshot: Snapshot, generation: runtime_state.RuntimeHandle) ![]runtime_state.GatewayBuild {
    var model_names: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer model_names.deinit(allocator);
    try model_names.ensureTotalCapacity(allocator, @intCast(snapshot.models.len));
    for (snapshot.models) |item| {
        // The catalog keys models by name, so two models sharing an id would
        // otherwise reach this map unchecked.
        const entry = model_names.getOrPutAssumeCapacity(item.id);
        if (entry.found_existing) return error.DuplicateModelId;
        entry.value_ptr.* = item.name;
    }

    var mcp_names: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer mcp_names.deinit(allocator);
    try mcp_names.ensureTotalCapacity(allocator, @intCast(snapshot.mcp_servers.len));
    for (snapshot.mcp_servers) |item| {
        const entry = mcp_names.getOrPutAssumeCapacity(item.id);
        if (entry.found_existing) return error.DuplicateMcpId;
        entry.value_ptr.* = item.name;
    }

    var builds: std.ArrayList(runtime_state.GatewayBuild) = .empty;
    errdefer {
        for (builds.items) |build| if (!build.installed) build.gateway.deinit();
        builds.deinit(allocator);
    }
    try builds.ensureTotalCapacity(allocator, snapshot.gateways.len);
    for (snapshot.gateways) |item| {
        if (item.model_ids.len > 4096 or item.mcp_server_ids.len > 4096 or item.credentials.len > 256) return error.RuntimeSnapshotTooLarge;
        const gateway = try runtime_state.VirtualGateway.create(allocator, item.id, item.name);
        errdefer gateway.deinit();
        gateway.catalog_handle = generation.clone();
        for (item.model_ids) |model_id| {
            const model_name = model_names.get(model_id) orelse return error.UnknownGatewayModel;
            try gateway.addModel(generation.catalog().resolveRoute(model_name) orelse return error.UnknownGatewayModel);
        }
        for (item.mcp_server_ids) |mcp_id| {
            const mcp_name = mcp_names.get(mcp_id) orelse return error.UnknownGatewayMcp;
            try gateway.addMcp(generation.catalog().resolveMcp(mcp_name) orelse return error.UnknownGatewayMcp);
        }
        for (item.credentials) |credential| try gateway.addCredential(credential.token_subject, credential.id);
        builds.appendAssumeCapacity(.{ .gateway = gateway });
    }
    return builds.toOwnedSlice(allocator);
}

fn destroyBuilds(allocator: std.mem.Allocator, builds: []runtime_state.GatewayBuild) void {
    for (builds) |build| if (!build.installed) build.gateway.deinit();
    allocator.free(builds);
}

fn fetchAndApply(
    allocator: std.mem.Allocator,
    url: []const u8,
    token: []const u8,
    current_revision: i64,
    manager: *runtime_state.RuntimeManager,
    registry: *runtime_state.Registry,
    statuses: *catalog_mod.ModelStatusRegistry,
) !i64 {
    const body = try fetch(allocator, url, token);
    defer allocator.free(body);
    var parsed = try parseSnapshot(allocator, body);
    defer parsed.deinit();
    return applySnapshot(allocator, parsed.value, current_revision, manager, registry, statuses);
}

fn applySnapshot(allocator: std.mem.Allocator, snapshot: Snapshot, current_revision: i64, manager: *runtime_state.RuntimeManager, registry: *runtime_state.Registry, statuses: *catalog_mod.ModelStatusRegistry) !i64 {
    try validateSnapshot(snapshot);
    if (snapshot.revision <= current_revision) return current_revision;

    const catalog = try buildCatalog(allocator, snapshot, statuses);
    var staged = try manager.stage(catalog);
    defer staged.deinit();
    const builds = try buildGateways(allocator, snapshot, staged);
    defer destroyBuilds(allocator, builds);
    try runtime_state.sync.publishAndInstall(allocator, manager, registry, &staged, builds);
    return snapshot.revision;
}

fn waitForRevision(allocator: std.mem.Allocator, events_url: []const u8, token: []const u8, after: i64) !i64 {
    const url = try std.fmt.allocPrint(allocator, "{s}?after={d}", .{ events_url, after });
    defer allocator.free(url);
    // The backend long-polls for up to 30 seconds. Keep transport headroom so
    // normal timeout responses are not mistaken for dependency failures.
    const body = try fetchWithTimeout(allocator, url, token, 35_000);
    defer allocator.free(body);
    var parsed = try std.json.parseFromSlice(RuntimeEvent, allocator, body, .{ .ignore_unknown_fields = false });
    defer parsed.deinit();
    if (parsed.value.revision <= 0) return error.UnsupportedRuntimeSnapshot;
    return parsed.value.revision;
}

pub const Synchronizer = struct {
    allocator: std.mem.Allocator,
    source: Source,
    // Stamp of the last snapshot file read, and the error that version failed
    // with, if any. Used only by the file source and only on the synchronizer
    // thread after `init`.
    file_stamp: ?FileStamp,
    manager: *runtime_state.RuntimeManager,
    registry: *runtime_state.Registry,
    statuses: *catalog_mod.ModelStatusRegistry,
    revision: std.atomic.Value(i64),
    stop_fd: sys.Fd,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    // Completed fetch/apply attempts that failed. Observability and tests only.
    failures: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: std.mem.Allocator, source: Source, loaded: *const LoadedRuntime) !*Synchronizer {
        const self = try allocator.create(Synchronizer);
        errdefer allocator.destroy(self);
        const owned_source = try source.dupe(allocator);
        errdefer owned_source.free(allocator);
        self.* = .{
            .allocator = allocator,
            .source = owned_source,
            .file_stamp = loaded.file_stamp,
            .manager = loaded.manager,
            .registry = loaded.gateways,
            .statuses = loaded.model_statuses,
            .revision = .init(loaded.revision),
            .stop_fd = try sys.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK),
        };
        return self;
    }

    pub fn start(self: *Synchronizer, signal_mask: *const platform.process_signals.TerminationSignalMask) !void {
        try signal_mask.requireForThreadCreation();
        if (self.thread != null) return error.AlreadyStarted;
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
    }

    pub fn deinit(self: *Synchronizer) void {
        if (self.thread) |thread| {
            self.stopping.store(true, .release);
            sys.wake(self.stop_fd);
            thread.join();
        }
        sys.close(self.stop_fd);
        self.source.free(self.allocator);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    // Every attempt, successful or not, is followed by the reconciliation
    // interval: a control plane that refuses connections or serves an invalid
    // snapshot is retried once per second, not in a tight loop. A failure is
    // logged when it starts or changes, and recovery is logged once.
    fn threadMain(self: *Synchronizer) void {
        var last_error: ?anyerror = null;
        while (!self.stopping.load(.acquire)) {
            if (self.syncOnce()) |revision| {
                self.revision.store(revision, .release);
                if (last_error != null) std.debug.print("runtime synchronization recovered at revision {d}\n", .{revision});
                last_error = null;
            } else |err| {
                _ = self.failures.fetchAdd(1, .monotonic);
                const changed = if (last_error) |previous| previous != err else true;
                if (changed) std.debug.print("runtime synchronization failed: {s}; retrying every second\n", .{@errorName(err)});
                last_error = err;
            }
            if (self.awaitRetry()) return;
        }
    }

    fn syncOnce(self: *Synchronizer) !i64 {
        const current_revision = self.revision.load(.acquire);
        return switch (self.source) {
            .remote => |remote| fetchAndApply(
                self.allocator,
                remote.snapshot_url,
                remote.token,
                current_revision,
                self.manager,
                self.registry,
                self.statuses,
            ),
            .file => |path| self.applyFileIfChanged(path, current_revision),
        };
    }

    // Only remember successfully applied/ignored stamps. Failed reads, parsing
    // and staging are retried at the reconciliation interval, including OOM.
    fn applyFileIfChanged(self: *Synchronizer, path: []const u8, current_revision: i64) !i64 {
        const path_z = try self.allocator.dupeZ(u8, path);
        defer self.allocator.free(path_z);
        const stamp = try fileStamp(path_z);
        if (self.file_stamp) |previous| {
            if (std.meta.eql(previous, stamp)) {
                return current_revision;
            }
        }
        const body = try readSnapshotFile(self.allocator, path_z);
        defer self.allocator.free(body);
        const revision = try self.applyFileSnapshot(body, current_revision);
        self.file_stamp = stamp;
        return revision;
    }

    fn applyFileSnapshot(self: *Synchronizer, body: []const u8, current_revision: i64) !i64 {
        var parsed = try parseSnapshot(self.allocator, body);
        defer parsed.deinit();
        if (parsed.value.revision <= current_revision) {
            std.debug.print("runtime snapshot file changed but its revision {d} is not newer than the installed revision {d}; increase revision to apply it\n", .{ parsed.value.revision, current_revision });
            return current_revision;
        }
        return applySnapshot(self.allocator, parsed.value, current_revision, self.manager, self.registry, self.statuses);
    }

    fn awaitRetry(self: *Synchronizer) bool {
        var fds = [_]std.posix.pollfd{.{ .fd = self.stop_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        _ = std.posix.poll(&fds, 1_000) catch return self.stopping.load(.acquire);
        if (fds[0].revents & std.posix.POLL.IN != 0) sys.drainEventFd(self.stop_fd);
        return self.stopping.load(.acquire);
    }
};

test "runtime rejects schema v1 snapshots" {
    const body =
        \\{"schema_version":1,"revision":1,"providers":[{"id":"provider","name":"Provider","kind":"openai","config":{"api_key":"test-only","base_url":"http://127.0.0.1/v1"}}],"models":[{"id":"model-id","name":"model","upstream_model":"upstream","provider_account_id":"provider"}],"mcp_servers":[],"gateways":[]}
    ;
    try std.testing.expectError(error.UnsupportedRuntimeSnapshot, decodeAndBuild(std.testing.allocator, body));
}

test "runtime rejects unknown schema v3 fields" {
    const body =
        \\{"schema_version":3,"revision":1,"providers":[],"models":[],"mcp_servers":[],"gateways":[],"unknown":true}
    ;
    try std.testing.expectError(error.UnknownField, decodeAndBuild(std.testing.allocator, body));
}

test "runtime rejects unknown nested provider config fields" {
    const body =
        \\{"schema_version":3,"revision":1,"providers":[{"id":"provider","name":"Provider","kind":"openai","config":{"api_key":"test-only","base_url":"http://127.0.0.1/v1","unknown":true}}],"models":[],"mcp_servers":[],"gateways":[]}
    ;
    try std.testing.expectError(error.InvalidProviderConfig, decodeAndBuild(std.testing.allocator, body));
}

test "runtime strictly compiles schema v3 remotes and evaluator" {
    const body =
        \\{"schema_version":3,"revision":1,"providers":[{"id":"provider","name":"Provider","kind":"openai","config":{"api_key":"test-only","base_url":"http://127.0.0.1/v1"}}],"models":[{"id":"model-id","name":"model","remotes":[{"id":"first","provider_account_id":"provider","upstream_model":"one","position":1024,"api_surface":"openai_chat","usage_dialect":"openai_chat.v1","pricing_calculator":"openai_chat.v1"},{"id":"second","provider_account_id":"provider","upstream_model":"two","position":300,"api_surface":"openai_chat","usage_dialect":"openai_chat.v1","pricing_calculator":"openai_chat.v1"}],"evaluator":{"kind":"quota_fallback","probe_after_seconds":30}}],"mcp_servers":[],"gateways":[]}
    ;
    var loaded = try decodeAndBuild(std.testing.allocator, body);
    defer loaded.deinit();
    var handle = loaded.manager.currentHandle();
    defer handle.deinit();
    const model = handle.catalog().resolveRoute("model").?;
    try std.testing.expectEqual(@as(usize, 2), model.remotes.len);
    try std.testing.expectEqualStrings("second", model.remotes[0].id);
    try std.testing.expectEqual(@as(u16, 300), model.remotes[0].position);
    try std.testing.expectEqual(@as(u16, 1024), model.remotes[1].position);
    try std.testing.expectEqual(@as(u32, 30), model.evaluator.quota_fallback.probe_after_seconds);
}

test "runtime rejects model remote positions above backend bound" {
    const body =
        \\{"schema_version":3,"revision":1,"providers":[],"models":[{"id":"model-id","name":"model","remotes":[{"id":"remote","provider_account_id":"provider","upstream_model":"one","position":32768,"api_surface":"openai_chat","usage_dialect":"openai_chat.v1","pricing_calculator":"openai_chat.v1"}]}],"mcp_servers":[],"gateways":[]}
    ;
    try std.testing.expectError(error.InvalidModelRemotePosition, decodeAndBuild(std.testing.allocator, body));
}

test "runtime rejects unsupported telemetry combinations" {
    const body =
        \\{"schema_version":3,"revision":1,"providers":[{"id":"provider","name":"Provider","kind":"openai","config":{"api_key":"test-only","base_url":"http://127.0.0.1/v1"}}],"models":[{"id":"model-id","name":"model","remotes":[{"id":"remote","provider_account_id":"provider","upstream_model":"one","position":0,"api_surface":"anthropic_messages","usage_dialect":"anthropic_messages.v1","pricing_calculator":"anthropic_messages.v1"}]}],"mcp_servers":[],"gateways":[]}
    ;
    try std.testing.expectError(error.InvalidTelemetryCombination, decodeAndBuild(std.testing.allocator, body));
}

test "synchronizer waits between failed fetches" {
    var mask = platform.process_signals.TerminationSignalMask.block();
    defer mask.deinit();
    var loaded = try decodeAndBuild(std.testing.allocator,
        \\{"schema_version":3,"revision":1,"providers":[],"models":[],"mcp_servers":[],"gateways":[]}
    );
    defer loaded.deinit();

    // A bound socket that never listens refuses every connection at once, so
    // a retry loop without a wait would fail thousands of times per second.
    const fd: i32 = @intCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    defer _ = linux.close(fd);
    var addr = linux.sockaddr.in{ .family = linux.AF.INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }), .zero = [_]u8{0} ** 8 };
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))));
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.getsockname(fd, @ptrCast(&addr), &len)));
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/internal/v1/runtime-snapshot", .{std.mem.bigToNative(u16, addr.port)});
    defer std.testing.allocator.free(url);

    const sync = try Synchronizer.init(std.testing.allocator, .{ .remote = .{ .snapshot_url = url, .events_url = url, .token = "0123456789abcdef0123456789abcdef" } }, &loaded);
    try sync.start(&mask);
    var no_fds: [0]std.posix.pollfd = .{};
    _ = std.posix.poll(&no_fds, 1_500) catch {};
    const failures = sync.failures.load(.acquire);
    sync.deinit();

    try std.testing.expect(failures >= 1);
    try std.testing.expect(failures <= 3);
}

test "runtime rejects duplicate model and MCP ids" {
    const duplicate_models =
        \\{"schema_version":3,"revision":1,"providers":[{"id":"provider","name":"Provider","kind":"openai","config":{"api_key":"test-only","base_url":"http://127.0.0.1/v1"}}],"models":[{"id":"same","name":"first","remotes":[{"id":"r1","provider_account_id":"provider","upstream_model":"one","position":0,"api_surface":"openai_chat","usage_dialect":"openai_chat.v1","pricing_calculator":"openai_chat.v1"}]},{"id":"same","name":"second","remotes":[{"id":"r2","provider_account_id":"provider","upstream_model":"two","position":0,"api_surface":"openai_chat","usage_dialect":"openai_chat.v1","pricing_calculator":"openai_chat.v1"}]}],"mcp_servers":[],"gateways":[]}
    ;
    try std.testing.expectError(error.DuplicateModelId, decodeAndBuild(std.testing.allocator, duplicate_models));

    const duplicate_mcp =
        \\{"schema_version":3,"revision":1,"providers":[],"models":[],"mcp_servers":[{"id":"same","name":"first","upstream_url":"http://127.0.0.1/mcp"},{"id":"same","name":"second","upstream_url":"http://127.0.0.1/mcp"}],"gateways":[]}
    ;
    try std.testing.expectError(error.DuplicateMcpId, decodeAndBuild(std.testing.allocator, duplicate_mcp));
}

const test_snapshot_empty =
    \\{"schema_version":3,"revision":1,"providers":[],"models":[],"mcp_servers":[],"gateways":[]}
;
const test_snapshot_with_model =
    \\{"schema_version":3,"revision":2,"providers":[{"id":"provider","name":"Provider","kind":"openai","config":{"api_key":"test-only","base_url":"http://127.0.0.1/v1"}}],"models":[{"id":"model-id","name":"model","remotes":[{"id":"remote","provider_account_id":"provider","upstream_model":"upstream","position":0,"api_surface":"openai_chat","usage_dialect":"openai_chat.v1","pricing_calculator":"openai_chat.v1"}]}],"mcp_servers":[],"gateways":[{"id":"gateway","name":"Gateway","model_ids":["model-id"],"mcp_server_ids":[],"credentials":[{"id":"credential","token_subject":"subject"}]}]}
;

fn testSnapshotPath(buffer: []u8, tag: []const u8) ![:0]u8 {
    return std.fmt.bufPrintZ(buffer, "/tmp/kosmoy-gateway-{s}-{d}-{d}.json", .{ tag, linux.getpid(), sys.monotonicNs() });
}

fn writeTestFile(path: [:0]const u8, bytes: []const u8) !void {
    const rc = linux.openat(linux.AT.FDCWD, path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return error.TestFileWriteFailed;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var written: usize = 0;
    while (written < bytes.len) {
        const n = linux.write(fd, bytes[written..].ptr, bytes.len - written);
        if (linux.errno(n) != .SUCCESS) return error.TestFileWriteFailed;
        written += n;
    }
}

// Write-then-rename, the way an operator or a config-map update replaces a
// file atomically.
fn replaceTestFile(path: [:0]const u8, bytes: []const u8) !void {
    var buffer: [128]u8 = undefined;
    const staging = try std.fmt.bufPrintZ(&buffer, "{s}.next", .{path});
    try writeTestFile(staging, bytes);
    if (linux.errno(linux.renameat(linux.AT.FDCWD, staging.ptr, linux.AT.FDCWD, path.ptr)) != .SUCCESS) return error.TestFileWriteFailed;
}

fn awaitSyncedRevision(sync: *Synchronizer, revision: i64) !void {
    var attempts: usize = 0;
    while (sync.revision.load(.acquire) != revision) : (attempts += 1) {
        if (attempts == 50) return error.TestRevisionNotApplied;
        var no_fds: [0]std.posix.pollfd = .{};
        _ = std.posix.poll(&no_fds, 100) catch {};
    }
}

test "file source loads the startup runtime" {
    var buffer: [128]u8 = undefined;
    const path = try testSnapshotPath(&buffer, "startup");
    defer _ = linux.unlinkat(linux.AT.FDCWD, path.ptr, 0);
    try writeTestFile(path, test_snapshot_with_model);

    var loaded = try loadWhenAvailable(std.testing.allocator, .{ .file = path });
    defer loaded.deinit();
    try std.testing.expectEqual(@as(i64, 2), loaded.revision);
    try std.testing.expect(loaded.file_stamp != null);
    var handle = loaded.manager.currentHandle();
    defer handle.deinit();
    try std.testing.expect(handle.catalog().resolveRoute("model") != null);
    try std.testing.expectEqual(@as(usize, 1), loaded.gateways.count());
}

test "file source fails closed on a missing file" {
    try std.testing.expectError(error.RuntimeSnapshotFileUnreadable, loadWhenAvailable(std.testing.allocator, .{ .file = "/nonexistent/kosmoy-gateway-snapshot.json" }));
}

test "file source retries allocation failure without another file edit" {
    var buffer: [128]u8 = undefined;
    const path = try testSnapshotPath(&buffer, "retry-oom");
    defer _ = linux.unlinkat(linux.AT.FDCWD, path.ptr, 0);
    try writeTestFile(path, test_snapshot_empty);
    var loaded = try loadFile(std.testing.allocator, path);
    defer loaded.deinit();
    const sync = try Synchronizer.init(std.testing.allocator, .{ .file = path }, &loaded);
    defer sync.deinit();
    try replaceTestFile(path, test_snapshot_with_model);
    {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 2 });
        sync.allocator = failing.allocator();
        defer sync.allocator = std.testing.allocator;
        try std.testing.expectError(error.OutOfMemory, sync.syncOnce());
    }
    try std.testing.expectEqual(@as(i64, 2), try sync.syncOnce());
}

test "file source applies a newer revision and ignores an older one" {
    var mask = platform.process_signals.TerminationSignalMask.block();
    defer mask.deinit();
    var buffer: [128]u8 = undefined;
    const path = try testSnapshotPath(&buffer, "reload");
    defer _ = linux.unlinkat(linux.AT.FDCWD, path.ptr, 0);
    try writeTestFile(path, test_snapshot_empty);

    var loaded = try loadFile(std.testing.allocator, path);
    defer loaded.deinit();
    const sync = try Synchronizer.init(std.testing.allocator, .{ .file = path }, &loaded);
    defer sync.deinit();
    try sync.start(&mask);

    try replaceTestFile(path, test_snapshot_with_model);
    try awaitSyncedRevision(sync, 2);
    {
        var handle = loaded.manager.currentHandle();
        defer handle.deinit();
        try std.testing.expect(handle.catalog().resolveRoute("model") != null);
    }

    // An edit that does not raise the revision is reported and ignored.
    try replaceTestFile(path, test_snapshot_empty);
    var no_fds: [0]std.posix.pollfd = .{};
    _ = std.posix.poll(&no_fds, 1_500) catch {};
    try std.testing.expectEqual(@as(i64, 2), sync.revision.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), sync.failures.load(.acquire));

    // A broken file keeps failing on every interval until it changes; the
    // installed generation stays active.
    try replaceTestFile(path, "{broken");
    _ = std.posix.poll(&no_fds, 2_500) catch {};
    try std.testing.expect(sync.failures.load(.acquire) >= 2);
    try std.testing.expectEqual(@as(i64, 2), sync.revision.load(.acquire));
    var handle = loaded.manager.currentHandle();
    defer handle.deinit();
    try std.testing.expect(handle.catalog().resolveRoute("model") != null);
}
