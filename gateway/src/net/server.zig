const std = @import("std");
const GatewayShard = @import("shard.zig").GatewayShard;
const SocketAddress = @import("kosmoy-gateway-platform").SocketAddress;
const sys = @import("kosmoy-gateway-platform").linux;
const types = @import("kosmoy-gateway-platform");
const scheduler = @import("kosmoy-gateway-scheduler");
const forwarding = @import("kosmoy-gateway-forwarding");
const transport_mod = @import("kosmoy-gateway-upstream");
const auth = @import("kosmoy-gateway-security");
const runtime_state = @import("kosmoy-gateway-runtime-state");
const memory = @import("kosmoy-gateway-telemetry");
const startup_signals = @import("kosmoy-gateway-platform").process_signals;

// Server is the coordinator, not the I/O engine.
//
// The fast path lives in the fused execution shard: every shard owns both the
// downstream sockets and one shard-owned UpstreamTransport. Server decides how
// many shards and preparation workers exist, wires the cross-thread handles
// together, starts threads, then mostly disappears.  This separation keeps
// accept/read/write code free from setup policy and makes the ownership rules
// easier to audit.
pub const Server = struct {
    pub const TerminationSignalMask = startup_signals.TerminationSignalMask;

    pub fn blockTerminationSignals() TerminationSignalMask {
        return TerminationSignalMask.block();
    }

    pub const PreparationPool = scheduler.PreparationPool;
    pub const RequestContext = scheduler.RequestContext;
    pub const TransportLifecycleProbe = transport_mod.LifecycleProbe;
    pub const ShardInitStage = enum {
        completion_lanes,
        prepared_inbox,
        setup_descriptors,
        transport,
        shutdown_registration,
        auth_wake_attachment,
    };
    pub const RunHooks = struct {
        context: *anyopaque,
        run_shard: ?*const fn (*anyopaque, *GatewayShard, std.mem.Allocator, *const std.atomic.Value(bool)) anyerror!void = null,
        before_worker_stop: ?*const fn (*anyopaque, *scheduler.PreparationPool, []GatewayShard) void = null,
        after_shard_init_stage: ?*const fn (*anyopaque, usize, ShardInitStage) anyerror!void = null,
        after_transport_ready: ?*const fn (*anyopaque, usize, *GatewayShard) anyerror!void = null,
        before_curl_release: ?*const fn (*anyopaque) void = null,
    };

    allocator: std.mem.Allocator,
    address: SocketAddress,
    shard_count: usize,
    preparation_worker_count: usize,
    limits: GatewayShard.Limits,
    authenticator: auth.Authenticator,
    // The preparation seam: the API layer supplies behavior, the pool consumes
    // it. Stored here so `run` no longer reaches into the router for the
    // preparer factory.
    preparer: forwarding.Preparer,
    shutdown: ShutdownCoordinator,
    process_signals: ProcessSignalMonitor,
    auth_publisher: *runtime_state.AuthPublisher,
    test_hooks: ?RunHooks = null,
    // Mandatory per-request telemetry staging engine.
    metrics_engine: *memory.MetricsEngine,
    // Temporary experiment counters for the fused-shard topology.
    instrument_enabled: bool = false,

    // Data-plane construction policy: bind port, topology and the per-shard
    // limits. `limits` is the same `GatewayShard.Limits` struct the shards
    // enforce.
    pub const Config = struct {
        port: u16,
        preparation_workers: u16,
        shard_count: usize,
        limits: GatewayShard.Limits,
    };

    // Borrowed capabilities the server wires into the shards and the
    // preparation pool. `preparer` supplies preparation behavior; `authenticator`
    // gates downstream requests; `telemetry` and `instrument` are the
    // observability knobs (previously installed after `init` via
    // `setMetrics`/`setInstrument` — now visible at construction). Nothing here
    // is owned or destroyed by `Server`.
    pub const Dependencies = struct {
        preparer: forwarding.Preparer,
        authenticator: auth.Authenticator,
        telemetry: Telemetry = .{},
        instrument: Instrument = .{},
    };

    pub const Telemetry = struct {
        engine: ?*memory.MetricsEngine = null,
    };

    pub const Instrument = struct {
        enabled: bool = false,
    };

    pub fn init(allocator: std.mem.Allocator, config: Config, deps: Dependencies) !Server {
        if (config.preparation_workers == 0) return error.InvalidWorkerCount;
        if (deps.telemetry.engine == null) return error.MissingMetricsEngine;
        _ = reportDescriptorBudget(sys.raiseDescriptorLimit(), config.shard_count, config.limits.max_clients_per_shard);
        return initWithShardCount(allocator, config, deps);
    }

    // Every admitted client holds one descriptor, so the configured ceiling
    // needs at least shards x max_clients_per_shard of the (raised) soft
    // RLIMIT_NOFILE. Below that, shards pause accepting while descriptors are
    // exhausted instead of admitting up to their ceiling. Returns whether the
    // warning was printed; an unreadable limit (0) prints nothing.
    fn reportDescriptorBudget(descriptor_limit: u64, shard_count: usize, max_clients_per_shard: usize) bool {
        const wanted = std.math.mul(u64, shard_count, max_clients_per_shard) catch std.math.maxInt(u64);
        if (descriptor_limit == 0 or descriptor_limit >= wanted) return false;
        std.debug.print("warning: RLIMIT_NOFILE {d} is below shards x max clients per shard ({d}); shards pause accepting while descriptors are exhausted\n", .{ descriptor_limit, wanted });
        return true;
    }

    fn initWithShardCount(allocator: std.mem.Allocator, config: Config, deps: Dependencies) !Server {
        if (config.shard_count == 0 or config.shard_count > std.math.maxInt(types.ShardId)) return error.InvalidShardCount;
        sys.ignoreSigPipe();
        var process_signals = try ProcessSignalMonitor.init();
        errdefer process_signals.deinit();
        var shutdown = try ShutdownCoordinator.init(allocator, config.shard_count);
        errdefer shutdown.deinit();
        const registry = deps.authenticator.registry orelse return error.MissingAuthenticationRegistry;
        const lane_pairs = std.math.mul(usize, @as(usize, config.preparation_workers), config.shard_count) catch return error.InvalidTopology;
        if (lane_pairs > scheduler.max_lane_pairs) return error.InvalidTopology;
        const auth_publisher = try runtime_state.AuthPublisher.create(allocator, registry, config.shard_count);
        return .{
            .allocator = allocator,
            .address = SocketAddress.anyIpv4(config.port),
            .shard_count = config.shard_count,
            // Every shard is a fused execution shard: it owns downstream
            // sockets and one UpstreamTransport. Preparation workers are the only
            // separate upstream threads, for the large-body slow path.
            .preparation_worker_count = config.preparation_workers,
            .limits = config.limits,
            .authenticator = deps.authenticator,
            .preparer = deps.preparer,
            .shutdown = shutdown,
            .process_signals = process_signals,
            .auth_publisher = auth_publisher,
            .metrics_engine = deps.telemetry.engine orelse return error.MissingMetricsEngine,
            .instrument_enabled = deps.instrument.enabled,
        };
    }

    pub fn deinit(self: *Server) void {
        if (self.authenticator.registry) |registry| registry.auth_publisher = null;
        self.auth_publisher.destroy();
        self.shutdown.deinit();
        self.process_signals.deinit();
    }

    // Tests construct a server with zero preparation workers so run() can
    // exercise its startup-failure cleanup (signal mask restoration) after the
    // coordinator is already built. Production init rejects that topology
    // eagerly.
    pub fn initForTesting(allocator: std.mem.Allocator, config: Config, deps: Dependencies) !Server {
        var test_deps = deps;
        if (test_deps.telemetry.engine == null) test_deps.telemetry.engine = testingMetricsEngine();
        return initWithShardCount(allocator, config, test_deps);
    }

    fn testingMetricsEngine() *memory.MetricsEngine {
        const TestEngine = struct {
            var engine: memory.MetricsEngine = .{ .allocator = std.testing.allocator };
        };
        return &TestEngine.engine;
    }

    pub fn setRunHooksForTesting(self: *Server, hooks: RunHooks) void {
        self.test_hooks = hooks;
    }

    pub fn stop(self: *Server) void {
        self.shutdown.requestStop();
    }

    pub fn run(self: *Server, termination_signal_mask: *const TerminationSignalMask) !void {
        // The preparation pool spawns worker threads, the signal-monitor thread
        // and the shard threads all inherit the process signal mask, so verify
        // the startup proof explicitly at this thread-spawn boundary.
        // `Server.init` already self-protects by blocking the mask through
        // `ProcessSignalMonitor.init`; this is the explicit verification per
        // the startup safety contract, the same check the runtime synchronizer
        // and the usage publisher run before they start their threads. Runs
        // before any thread creation.
        try termination_signal_mask.requireForThreadCreation();
        var preparation_pool = try scheduler.PreparationPool.init(self.allocator, .{
            .preparation_worker_count = self.preparation_worker_count,
            .shard_count = self.shard_count,
            .max_active_transfers = transport_mod.Limits.max_active_transfers,
        }, self.preparer);
        defer preparation_pool.deinit();
        preparation_pool.instrument.enabled = self.instrument_enabled;

        // These arrays store the actual thread-local transports. They are allocated
        // once during startup; no per-session allocation is needed.
        const shards = try self.allocator.alloc(GatewayShard, self.shard_count);
        defer self.allocator.free(shards);

        // Declare global curl cleanup before shard cleanup so LIFO defer order
        // destroys every CURLM/easy handle first.
        try transport_mod.acquireGlobal();
        defer {
            if (self.test_hooks) |hooks| if (hooks.before_curl_release) |observe| observe(hooks.context);
            transport_mod.releaseGlobal();
        }

        const threads = try self.allocator.alloc(std.Thread, self.shard_count);
        defer self.allocator.free(threads);

        var initialized_shards: usize = 0;
        defer {
            for (shards[0..initialized_shards]) |*shard| shard.deinit(self.allocator);
        }
        // Stop callers only know server-owned eventfds. Clearing this registry
        // before GatewayShard.deinit closes them prevents a late stop from writing to
        // a descriptor which Linux may already have reused for an unrelated fd.
        defer {
            self.auth_publisher.detachWakes();
            self.shutdown.unregisterAll();
        }
        for (shards, 0..) |*shard, idx| {
            var shard_auth = self.authenticator;
            shard_auth.slot = self.auth_publisher.slot(idx);
            shard.* = GatewayShard.init(@intCast(idx), &preparation_pool, shard_auth, self.limits);
            // From this point the shard's default-valued destructors are valid.
            // Every later reached state is unwound by GatewayShard.deinit.
            initialized_shards += 1;
            shard.allocator = self.allocator;
            shard.metrics_engine = self.metrics_engine;
            shard.metrics_lane = self.metrics_engine.laneForShard(idx);
            try shard.initCompletionLanes(self.allocator, self.preparation_worker_count);
            try self.afterShardInitStage(idx, .completion_lanes);
            try shard.prepared_inbox.init(self.allocator, self.preparation_worker_count);
            try self.afterShardInitStage(idx, .prepared_inbox);
            try shard.setup(self.allocator, self.address);
            try self.afterShardInitStage(idx, .setup_descriptors);
            try shard.makeTransport(self.allocator);
            if (self.test_hooks) |hooks| if (hooks.after_transport_ready) |observe| try observe(hooks.context, idx, shard);
            try self.afterShardInitStage(idx, .transport);
            // Preparation workers only get this narrow handle: where to put
            // completions and prepared results and which eventfd wakes the owning
            // shard. They do not receive the session table or client fd, by design.
            preparation_pool.shards[idx] = .{
                .event_fd = shard.event_fd,
                .completions = &shard.completions,
                .prepared_inbox = &shard.prepared_inbox,
                .stop_requested = &self.shutdown.stopping,
            };
            self.shutdown.register(idx, shard.event_fd);
            try self.afterShardInitStage(idx, .shutdown_registration);
            self.auth_publisher.attachWake(idx, shard.event_fd);
            try self.afterShardInitStage(idx, .auth_wake_attachment);
        }
        try preparation_pool.start();
        // Preparation workers hold pointers to shard completion queues, so
        // they must be joined before shard teardown invalidates those queues.
        defer preparation_pool.stopAndJoin();

        // SIGINT and SIGTERM were blocked before preparation worker threads were created, so
        // every child inherited the mask. This one thread owns their signalfd;
        // it converts kernel delivery into the same ordinary coordinator call
        // used by fatal shard failure and embedding callers.
        try self.process_signals.start(&self.shutdown);
        defer self.process_signals.stopAndJoin();

        var started_shards: usize = 0;
        errdefer {
            self.shutdown.requestStop();
            for (threads[0..started_shards]) |thread| thread.join();
        }
        for (shards, threads) |*shard, *thread| {
            thread.* = try std.Thread.spawn(.{}, shardMain, .{ shard, self.allocator, &self.shutdown, self.test_hooks });
            started_shards += 1;
        }

        std.debug.print("kosmoy-gateway listening on 0.0.0.0:{} with {} fused shards and {} preparation workers\n", .{ std.mem.bigToNative(u16, self.address.addr.port), self.shard_count, self.preparation_worker_count });

        for (threads) |thread| {
            thread.join();
        }
        // The spawn-failure errdefer must not join these handles a second time if
        // a recorded shard failure is returned below.
        started_shards = 0;
        if (self.test_hooks) |hooks| if (hooks.before_worker_stop) |observe| observe(hooks.context, &preparation_pool, shards);
        if (self.shutdown.fatalError()) |err| return err;
    }

    fn afterShardInitStage(self: *Server, shard_index: usize, stage: ShardInitStage) !void {
        if (self.test_hooks) |hooks| if (hooks.after_shard_init_stage) |observe| try observe(hooks.context, shard_index, stage);
    }
};

fn shardMain(shard: *GatewayShard, allocator: std.mem.Allocator, shutdown: *ShutdownCoordinator, test_hooks: ?Server.RunHooks) void {
    const result = if (test_hooks) |hooks|
        if (hooks.run_shard) |run_shard| run_shard(hooks.context, shard, allocator, &shutdown.stopping) else shard.runUntilStopped(allocator, &shutdown.stopping)
    else
        shard.runUntilStopped(allocator, &shutdown.stopping);
    result catch |err| {
        std.debug.print("shard {} failed: {s}\n", .{ shard.id, @errorName(err) });
        shutdown.fail(err);
    };
}

const ErrorInt = std.meta.Int(.unsigned, @bitSizeOf(anyerror));

const ShutdownCoordinator = struct {
    allocator: std.mem.Allocator,
    wake_fds: []sys.Fd,
    // std.Io.Mutex is a futex mutex with an uncontended fast path. The stop path
    // is not hot, so no hand-rolled spin/futex variant is warranted here.
    lock: std.Io.Mutex = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    fatal_error: std.atomic.Value(ErrorInt) = .init(0),

    fn init(allocator: std.mem.Allocator, shard_count: usize) !ShutdownCoordinator {
        const wake_fds = try allocator.alloc(sys.Fd, shard_count);
        @memset(wake_fds, -1);
        return .{ .allocator = allocator, .wake_fds = wake_fds };
    }

    fn deinit(self: *ShutdownCoordinator) void {
        self.allocator.free(self.wake_fds);
        self.wake_fds = &.{};
    }

    fn register(self: *ShutdownCoordinator, shard_index: usize, event_fd: sys.Fd) void {
        std.Io.Threaded.mutexLock(&self.lock);
        defer std.Io.Threaded.mutexUnlock(&self.lock);
        self.wake_fds[shard_index] = event_fd;
        if (self.stopping.load(.acquire)) sys.wake(event_fd);
    }

    fn unregisterAll(self: *ShutdownCoordinator) void {
        std.Io.Threaded.mutexLock(&self.lock);
        defer std.Io.Threaded.mutexUnlock(&self.lock);
        @memset(self.wake_fds, -1);
    }

    fn requestStop(self: *ShutdownCoordinator) void {
        self.stopping.store(true, .release);
        std.Io.Threaded.mutexLock(&self.lock);
        defer std.Io.Threaded.mutexUnlock(&self.lock);
        // eventfd writes are notifications, not ownership transfers. Each shard
        // wakes on its own fd and observes the one shared release/acquire flag.
        for (self.wake_fds) |event_fd| if (event_fd >= 0) sys.wake(event_fd);
    }

    fn fail(self: *ShutdownCoordinator, err: anyerror) void {
        // The error is published before any shard is woken. Competing failures
        // may all request shutdown, but only the first one becomes Server.run's
        // terminal result.
        _ = self.fatal_error.cmpxchgStrong(0, @intFromError(err), .release, .monotonic);
        self.requestStop();
    }

    fn fatalError(self: *const ShutdownCoordinator) ?anyerror {
        const value = self.fatal_error.load(.acquire);
        return if (value == 0) null else @errorFromInt(value);
    }
};

const ProcessSignalMonitor = struct {
    previous_mask: std.posix.sigset_t,
    signal_fd: sys.Fd,
    stop_fd: sys.Fd,
    thread: ?std.Thread = null,

    fn init() !ProcessSignalMonitor {
        const mask = startup_signals.terminationSet();

        // Do not install an async handler: allocators, locks, logging and the
        // Zig runtime are not signal-safe. Block first, before Server creates
        // any thread, and let all descendants inherit this exact mask.
        var previous_mask: std.posix.sigset_t = undefined;
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &mask, &previous_mask);
        errdefer std.posix.sigprocmask(std.posix.SIG.SETMASK, &previous_mask, null);

        const signal_fd = try std.posix.signalfd(-1, &mask, std.os.linux.SFD.CLOEXEC | std.os.linux.SFD.NONBLOCK);
        errdefer sys.close(signal_fd);
        const stop_fd = try sys.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
        errdefer sys.close(stop_fd);

        return .{
            .previous_mask = previous_mask,
            .signal_fd = signal_fd,
            .stop_fd = stop_fd,
        };
    }

    fn start(self: *ProcessSignalMonitor, shutdown: *ShutdownCoordinator) !void {
        self.thread = try std.Thread.spawn(.{}, signalMain, .{ self, shutdown });
    }

    fn stopAndJoin(self: *ProcessSignalMonitor) void {
        const thread = self.thread orelse return;
        sys.wake(self.stop_fd);
        thread.join();
        self.thread = null;
    }

    fn deinit(self: *ProcessSignalMonitor) void {
        self.stopAndJoin();
        // The monitor thread is gone before these descriptors close. Restore only
        // after every inheriting server thread has joined; otherwise a late
        // SIGTERM could take the default action on a still-running worker.
        self.drainPendingSignals();
        sys.close(self.stop_fd);
        sys.close(self.signal_fd);
        std.posix.sigprocmask(std.posix.SIG.SETMASK, &self.previous_mask, null);
    }

    fn drainPendingSignals(self: *ProcessSignalMonitor) void {
        var info: std.os.linux.signalfd_siginfo = undefined;
        while (true) {
            _ = sys.read(self.signal_fd, std.mem.asBytes(&info)) catch |err| switch (err) {
                error.Interrupted => continue,
                else => return,
            };
        }
    }

    fn signalMain(self: *ProcessSignalMonitor, shutdown: *ShutdownCoordinator) void {
        var poll_fds = [_]std.posix.pollfd{
            .{ .fd = self.signal_fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = self.stop_fd, .events = std.posix.POLL.IN, .revents = 0 },
        };
        while (true) {
            _ = std.posix.poll(&poll_fds, -1) catch return;
            if (poll_fds[0].revents & std.posix.POLL.IN != 0) {
                var info: std.os.linux.signalfd_siginfo = undefined;
                const bytes = std.mem.asBytes(&info);
                const count = sys.read(self.signal_fd, bytes) catch |err| switch (err) {
                    error.Interrupted, error.Again => continue,
                    else => return,
                };
                if (count == bytes.len) {
                    // This is ordinary thread context, not a handler. One
                    // process signal therefore follows exactly Server.stop's
                    // flag publication, shard wakeup and teardown ordering.
                    shutdown.requestStop();
                    return;
                }
            }
            if (poll_fds[1].revents & std.posix.POLL.IN != 0) return;
        }
    }
};

test "descriptor budget warns only below shards x max clients" {
    try std.testing.expect(Server.reportDescriptorBudget(1024, 4, 65536));
    try std.testing.expect(!Server.reportDescriptorBudget(1 << 20, 4, 65536));
    try std.testing.expect(!Server.reportDescriptorBudget(0, 4, 65536));
}
