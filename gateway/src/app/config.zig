const std = @import("std");
const builtin = @import("builtin");

// Configuration validation bounds.  These declarations are the single source
// for both runtime validation and the documentation registry parser.
pub const thread_count_min: u16 = 1;
pub const default_thread_cap: u16 = 4;
pub const jwt_secret_min_bytes: usize = 32;
pub const sync_token_min_bytes: usize = 32;

// Process configuration grouped by owning subsystem. Every subsystem reads only
// the group it needs; `main` passes runtime, telemetry and serving groups to the
// corresponding constructors instead of a universal bag.

// Signing and at-rest-encryption material. Never logged or exposed.
pub const SecurityConfig = struct {
    // Data-plane gateway JWT signing secret (>= 32 bytes).
    jwt_secret: []const u8,
};

// Where the runtime snapshot comes from: exactly one of the control plane's
// snapshot endpoint (`snapshot_url`, with `events_url`) or a local snapshot
// file in the same schema (`snapshot_file`, standalone mode).
pub const RuntimeConfig = struct {
    snapshot_url: ?[]const u8 = null,
    events_url: ?[]const u8 = null,
    snapshot_file: ?[]const u8 = null,
    // Bearer token for every control-plane endpoint the gateway calls
    // (snapshot, events, usage). Required whenever one of them is configured.
    sync_token: ?[]const u8 = null,
};

// Fused execution shards and the downstream admission/fairness bounds that are
// copied into every shard's `Limits` at startup.
pub const DataPlaneConfig = struct {
    // Each shard owns downstream sockets and one shard-owned UpstreamTransport;
    // there is no separate transport thread.
    shards: u16,
    max_clients_per_shard: usize = 65536,
    max_output_bytes_per_connection: usize = 64 * 1024 * 1024,
    max_output_bytes_per_shard: usize = 256 * 1024 * 1024,
    read_budget_bytes: usize = 64 * 1024,
    read_idle_timeout_seconds: u64 = 120,
    // Hybrid fastpath threshold: request bodies at or below this size are
    // prepared inline on the owning shard; larger bodies route to independent
    // preparation workers so large JSON/alias work cannot stall shard sockets.
    inline_prepare_threshold_bytes: usize = 8 * 1024,
    // Absolute upstream deadline in milliseconds (range 1_000..900_000, default
    // 120_000). Every transfer on every shard fails after this elapsed time;
    // pre-head timeouts map to a 504 semantic failure.
    upstream_deadline_ms: u32 = 120_000,
    // Per-shard retained read-capacity ceiling: the sum of every live session's
    // `read_buf.capacity`. An append that would cross it closes the connection.
    max_read_capacity_bytes_per_shard: usize = 256 * 1024 * 1024,
    // Read progress timeout: a `.reading` session holding a partial request
    // frame that receives no bytes for this long is closed (default 30 s).
    read_progress_timeout_seconds: u64 = 30,
    // Per-compiled-upstream-target active transfer cap, 1..512.
    isolation_active_cap: usize = 128,
    // Optional per-shard admission token rate in tokens/second.
    // 0 disables the limiter (default).
    isolation_token_rate_per_second: u32 = 0,
};

// Request-preparation worker topology.
pub const PreparationConfig = struct {
    preparation_workers: u16,
};

pub const ServerConfig = struct {
    server_port: u16 = 8080,
};

// Best-effort per-request telemetry and its background usage publisher. A null
// URL disables publication: the engine is never started and completed records
// are dropped at admission.
pub const TelemetryConfig = struct {
    usage_url: ?[]const u8 = null,
};

// Development observability: allocation tracking and the experiment counters.
pub const DiagnosticsConfig = struct {
    // Development memory observability. On by default in Debug builds so a
    // `zig build run` immediately provides allocator and /proc figures through
    // `GET /debug/memory`; the Debug default means ReleaseFast needs an explicit
    // `KOSMOY_GATEWAY_TRACK_ALLOCATIONS=1` to opt in.
    track_allocations: bool = false,
    // Temporary experiment counters for the fused-shard topology.
    // Printed at shutdown.
    instrument: bool = false,
};

pub const Config = struct {
    security: SecurityConfig,
    runtime: RuntimeConfig,
    data_plane: DataPlaneConfig,
    preparation: PreparationConfig,
    server: ServerConfig,
    telemetry: TelemetryConfig,
    diagnostics: DiagnosticsConfig,
};

pub fn load(env: *const std.process.Environ.Map) !Config {
    const cpu_count = effectiveCpuCount();
    var config = Config{
        .security = .{ .jwt_secret = try requiredJwtSecret(env) },
        .runtime = try loadRuntime(env),
        .data_plane = .{ .shards = @min(cpu_count, default_thread_cap) },
        .preparation = .{ .preparation_workers = @min(cpu_count, default_thread_cap) },
        .server = .{},
        .telemetry = .{ .usage_url = envValue(env, "KOSMOY_GATEWAY_USAGE_URL") },
        .diagnostics = .{ .track_allocations = builtin.mode == .Debug },
    };
    if (config.telemetry.usage_url != null and config.runtime.sync_token == null) {
        config.runtime.sync_token = try requiredSyncToken(env);
    }

    if (envValue(env, "KOSMOY_GATEWAY_PORT")) |value| config.server.server_port = try parsePort(value);
    if (envValue(env, "KOSMOY_GATEWAY_REACTORS")) |value| config.data_plane.shards = try parseThreadCount(value);
    if (envValue(env, "KOSMOY_GATEWAY_PREPARATION_WORKERS")) |value| config.preparation.preparation_workers = try parseThreadCount(value);
    if (envValue(env, "KOSMOY_GATEWAY_MAX_CLIENTS_PER_REACTOR")) |value| config.data_plane.max_clients_per_shard = try parseUnsignedValue(value);
    if (envValue(env, "KOSMOY_GATEWAY_MAX_OUTPUT_BYTES_PER_CONNECTION")) |value| config.data_plane.max_output_bytes_per_connection = try parseUnsignedValue(value);
    if (envValue(env, "KOSMOY_GATEWAY_MAX_OUTPUT_BYTES_PER_REACTOR")) |value| config.data_plane.max_output_bytes_per_shard = try parseUnsignedValue(value);
    if (envValue(env, "KOSMOY_GATEWAY_READ_BUDGET_BYTES")) |value| config.data_plane.read_budget_bytes = try parseUnsignedValue(value);
    if (envValue(env, "KOSMOY_GATEWAY_READ_IDLE_TIMEOUT_SECONDS")) |value| config.data_plane.read_idle_timeout_seconds = try parseTimeoutSeconds(value);
    if (envValue(env, "KOSMOY_GATEWAY_INLINE_PREPARE_THRESHOLD")) |value| config.data_plane.inline_prepare_threshold_bytes = try parseUnsignedValue(value);
    if (envValue(env, "KOSMOY_GATEWAY_UPSTREAM_DEADLINE_MS")) |value| config.data_plane.upstream_deadline_ms = try parseUpstreamDeadlineMs(value);
    if (envValue(env, "KOSMOY_GATEWAY_MAX_READ_CAPACITY_BYTES_PER_SHARD")) |value| config.data_plane.max_read_capacity_bytes_per_shard = try parseUnsignedValue(value);
    if (envValue(env, "KOSMOY_GATEWAY_READ_PROGRESS_TIMEOUT_SECONDS")) |value| config.data_plane.read_progress_timeout_seconds = try parseTimeoutSeconds(value);
    if (envValue(env, "KOSMOY_GATEWAY_ISOLATION_ACTIVE_CAP")) |value| config.data_plane.isolation_active_cap = try parseIsolationActiveCap(value);
    if (envValue(env, "KOSMOY_GATEWAY_ISOLATION_TOKEN_RATE_PER_SECOND")) |value| config.data_plane.isolation_token_rate_per_second = try parseIsolationTokenRate(value);
    if (envValue(env, "KOSMOY_GATEWAY_TRACK_ALLOCATIONS")) |value| config.diagnostics.track_allocations = try parseBool(value);
    if (envValue(env, "KOSMOY_GATEWAY_INSTRUMENT")) |value| config.diagnostics.instrument = try parseBool(value);

    return config;
}

fn loadRuntime(env: *const std.process.Environ.Map) !RuntimeConfig {
    const snapshot_file = envValue(env, "KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_FILE");
    const snapshot_url = envValue(env, "KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_URL");
    if (snapshot_file) |path| {
        if (snapshot_url != null) return error.ConflictingEnvironmentVariables;
        return .{ .snapshot_file = path };
    }
    return .{
        .snapshot_url = try requiredEnv(env, "KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_URL"),
        .events_url = try requiredEnv(env, "KOSMOY_GATEWAY_RUNTIME_EVENTS_URL"),
        .sync_token = try requiredSyncToken(env),
    };
}

fn parseThreadCount(value: []const u8) !u16 {
    const count = std.fmt.parseUnsigned(u16, value, 10) catch return error.InvalidEnvironmentVariable;
    if (count < thread_count_min) return error.InvalidEnvironmentVariable;
    return count;
}

fn parseUnsignedValue(value: []const u8) !usize {
    return std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidEnvironmentVariable;
}

// Read timeouts are configured in seconds and converted to nanoseconds in
// `main`; reject a value whose seconds * ns_per_s would overflow u64 so the
// conversion can never wrap silently.
fn parseTimeoutSeconds(value: []const u8) !u64 {
    const seconds = std.fmt.parseUnsigned(u64, value, 10) catch return error.InvalidEnvironmentVariable;
    if (seconds > std.math.maxInt(u64) / std.time.ns_per_s) return error.InvalidEnvironmentVariable;
    return seconds;
}

fn parseUpstreamDeadlineMs(value: []const u8) !u32 {
    const limits = @import("kosmoy-gateway-upstream").Limits;
    const ms = std.fmt.parseUnsigned(u32, value, 10) catch return error.InvalidEnvironmentVariable;
    if (ms < limits.min_upstream_deadline_ms or ms > limits.max_upstream_deadline_ms) return error.InvalidEnvironmentVariable;
    return ms;
}

fn parseIsolationActiveCap(value: []const u8) !usize {
    const limits = @import("kosmoy-gateway-upstream").Limits;
    const cap = std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidEnvironmentVariable;
    if (cap == 0 or cap > limits.max_active_transfers) return error.InvalidEnvironmentVariable;
    return cap;
}

// The token-rate field is u32; a larger value must be rejected, never silently
// truncated (every configurable bound retains a finite max).
fn parseIsolationTokenRate(value: []const u8) !u32 {
    return std.fmt.parseUnsigned(u32, value, 10) catch return error.InvalidEnvironmentVariable;
}

fn effectiveCpuCount() u16 {
    // On Linux Zig asks sched_getaffinity(), not only sysconf(), so defaults obey
    // a process affinity mask or container cpuset instead of oversubscribing it.
    const count = std.Thread.getCpuCount() catch 1;
    return @intCast(@min(count, std.math.maxInt(u16)));
}

fn parsePort(value: []const u8) !u16 {
    return std.fmt.parseUnsigned(u16, value, 10);
}

fn parseBool(value: []const u8) !bool {
    if (std.ascii.eqlIgnoreCase(value, "true") or std.mem.eql(u8, value, "1")) return true;
    if (std.ascii.eqlIgnoreCase(value, "false") or std.mem.eql(u8, value, "0")) return false;
    return error.InvalidEnvironmentVariable;
}

fn envValue(env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const value = env.get(name) orelse return null;
    return if (value.len == 0) null else value;
}

fn requiredEnv(env: *const std.process.Environ.Map, name: []const u8) ![]const u8 {
    const value = env.get(name) orelse return error.MissingEnvironmentVariable;
    if (value.len == 0) return error.MissingEnvironmentVariable;
    return value;
}

fn requiredJwtSecret(env: *const std.process.Environ.Map) ![]const u8 {
    const value = try requiredEnv(env, "KOSMOY_GATEWAY_JWT_SECRET");
    if (value.len < jwt_secret_min_bytes) return error.InvalidEnvironmentVariable;
    return value;
}

fn requiredSyncToken(env: *const std.process.Environ.Map) ![]const u8 {
    const value = try requiredEnv(env, "KOSMOY_GATEWAY_RUNTIME_SYNC_TOKEN");
    if (value.len < sync_token_min_bytes) return error.InvalidEnvironmentVariable;
    return value;
}
