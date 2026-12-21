const std = @import("std");
const kosmoy = @import("kosmoy-gateway");
const Server = kosmoy.net.Server;

// This file is intentionally boring.
//
// The executable only chooses an allocator, loads process config, creates the
// server, and transfers control to the networking layer.  Keeping main() small
// is useful in Zig: most real work can then be tested through the library module
// exported by root.zig.
pub fn main(init: std.process.Init) !void {
    const config = try kosmoy.config.load(init.environ_map);

    // Establish synchronous termination handling before any component can
    // create a thread. This outer
    // guard restores the caller's exact mask only after every later owner has
    // unwound; Server's signalfd monitor consumes the inherited blocked signals.
    var termination_signal_mask = Server.blockTerminationSignals();
    defer termination_signal_mask.deinit();

    // std.heap.smp_allocator is the fast default allocator for threaded servers.
    // When allocation tracking is enabled, install the counting wrapper around it
    // so the debug memory endpoint can report live/peak bytes.
    kosmoy.debug.memory.enabled = config.diagnostics.track_allocations;
    const allocator: std.mem.Allocator =
        if (config.diagnostics.track_allocations) kosmoy.debug.memory.tracker.allocator() else std.heap.smp_allocator;

    // One random UUID per process: the durable metrics `process_instance_id`.
    // Created before any serving thread so every telemetry record
    // carries a stable, collision-safe process identity for the whole lifetime.
    kosmoy.telemetry.initProcessIdentity();

    // Remote snapshot fetches use libcurl before Server acquires its own global
    // transport reference. Keep this reference until all background publishers
    // and server transports have joined.
    try kosmoy.upstream.acquireGlobal();
    defer kosmoy.upstream.releaseGlobal();

    var loaded_runtime = try kosmoy.bootstrap.loadRuntime(allocator, config);
    // The loaded runtime owns its catalog manager and gateway registry; teardown
    // (gateways first, then the manager) runs at this LIFO position, after every
    // server/flusher thread has joined.
    defer loaded_runtime.deinit();
    const manager = loaded_runtime.manager;
    const catalog = manager.current();
    std.debug.print("runtime catalog loaded: {} models, {} provider accounts, revision={}\n", .{ catalog.modelCount(), catalog.providerCount(), loaded_runtime.revision });

    const gateways = loaded_runtime.gateways;
    const jwt_service = try kosmoy.security.Service.init(config.security.jwt_secret);
    std.debug.print("virtual gateways loaded: {}\n", .{gateways.count()});

    // Per-request telemetry is constructed before the Server so its engine can
    // be wired into the Server's Dependencies at construction (no temporal
    // setMetrics). The engine preallocates one bounded lane per producer
    // (shard + preparation worker) at startup. The background flusher that
    // batches completed records to the control plane runs only when a usage
    // URL is configured; without one the engine is never started and records
    // are dropped at admission.
    var metrics_engine = try kosmoy.telemetry.MetricsEngine.init(allocator, config.data_plane.shards, config.preparation.preparation_workers);
    defer metrics_engine.deinit();
    const metrics_flusher: ?*kosmoy.telemetry_http.Flusher = if (config.telemetry.usage_url) |usage_url|
        try kosmoy.telemetry_http.Flusher.init(allocator, &metrics_engine, .{
            .url = usage_url,
            .token = config.runtime.sync_token.?,
        })
    else
        null;
    // Function-scoped so it runs at process exit, and declared before the
    // flusher deinit defer so LIFO runs it after the flusher has joined and
    // performed its final flush. A benchmark run must report zero dropped and
    // rejected records before its recorded data is trusted.
    defer {
        std.debug.print("metrics summary: pending={d} pending_bytes={d} rejected_disabled={d} dropped_capacity={d} retry_attempts={d} batches_dropped={d} records_dropped={d} batches_rejected={d} records_rejected={d} tx_failed={d} final_flush_dropped={d} oldest_queued_age_ns={d}\n", .{
            metrics_engine.pendingCount(),
            metrics_engine.pendingBytes(),
            metrics_engine.recordsRejectedDisabled(),
            metrics_engine.recordsDroppedCapacity(),
            metrics_engine.flushRetryAttempts(),
            metrics_engine.batchesDroppedRetryExhausted(),
            metrics_engine.recordsDroppedRetryExhausted(),
            metrics_engine.batchesRejected(),
            metrics_engine.recordsRejected(),
            metrics_engine.flushTransactionsFailed(),
            metrics_engine.finalFlushDroppedRecords(),
            metrics_engine.oldestQueuedAge(),
        });
    }
    if (metrics_flusher) |flusher| {
        try metrics_engine.start();
        try flusher.start(&termination_signal_mask);
    } else {
        std.debug.print("usage publication disabled: KOSMOY_GATEWAY_USAGE_URL is not set\n", .{});
    }
    defer if (metrics_flusher) |flusher| flusher.deinit();

    // Server.init creates the signalfd monitor for the mask established above.
    // Every startup thread already inherited that mask, and every
    // server/metrics thread created below inherits it too. Telemetry
    // and instrument are construction-time Dependencies; the testing hooks stay
    // behind `setRunHooksForTesting`.
    var server = try Server.init(allocator, .{
        .port = config.server.server_port,
        .preparation_workers = config.preparation.preparation_workers,
        .shard_count = config.data_plane.shards,
        .limits = .{
            .max_clients_per_shard = config.data_plane.max_clients_per_shard,
            .max_output_bytes_per_connection = config.data_plane.max_output_bytes_per_connection,
            .max_output_bytes_per_shard = config.data_plane.max_output_bytes_per_shard,
            .read_budget_bytes = config.data_plane.read_budget_bytes,
            // The config parser already bounds the seconds values so this
            // conversion cannot overflow; the checked multiply keeps the invariant
            // against any future direct-construction path.
            .read_idle_timeout_ns = std.math.mul(u64, config.data_plane.read_idle_timeout_seconds, std.time.ns_per_s) catch return error.InvalidEnvironmentVariable,
            .inline_prepare_threshold_bytes = config.data_plane.inline_prepare_threshold_bytes,
            .upstream_deadline_ms = config.data_plane.upstream_deadline_ms,
            .max_read_capacity_bytes_per_shard = config.data_plane.max_read_capacity_bytes_per_shard,
            .read_progress_timeout_ns = std.math.mul(u64, config.data_plane.read_progress_timeout_seconds, std.time.ns_per_s) catch return error.InvalidEnvironmentVariable,
            .isolation_active_cap = config.data_plane.isolation_active_cap,
            .isolation_token_rate_per_second = config.data_plane.isolation_token_rate_per_second,
        },
    }, .{
        .preparer = kosmoy.api.router.forwardedChatPreparer(),
        .authenticator = .{ .jwt_service = jwt_service, .registry = gateways },
        .telemetry = .{ .engine = &metrics_engine },
        .instrument = .{ .enabled = config.diagnostics.instrument },
    });
    defer server.deinit();

    const runtime_sync = try kosmoy.runtime_remote.Synchronizer.init(
        allocator,
        kosmoy.bootstrap.runtimeSource(config),
        &loaded_runtime,
    );
    defer runtime_sync.deinit();
    try runtime_sync.start(&termination_signal_mask);

    try server.run(&termination_signal_mask);
}
