const std = @import("std");
const linux = std.os.linux;
const client_session = @import("client_session.zig");
const output_heap = @import("output_heap.zig");
const tombstones = @import("tombstones.zig");
const SocketAddress = @import("kosmoy-gateway-platform").SocketAddress;
const epoll = @import("epoll.zig");
const sys = @import("kosmoy-gateway-platform").linux;
const types = @import("kosmoy-gateway-platform");
const scheduler = @import("kosmoy-gateway-scheduler");
const queues = @import("kosmoy-gateway-scheduler");
const messages = @import("kosmoy-gateway-upstream").messages;
const forwarding = @import("kosmoy-gateway-forwarding");
const transport_mod = @import("kosmoy-gateway-upstream");
const auth = @import("kosmoy-gateway-security");
const jwt = @import("kosmoy-gateway-security");
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const memory = @import("kosmoy-gateway-telemetry");
const shard_read = @import("shard/read_path.zig");
const shard_write = @import("shard/write_path.zig");
const shard_admission = @import("shard/admission.zig");
const shard_upstream = @import("shard/upstream_bridge.zig");
const shard_metrics = @import("shard/metrics.zig");

// Special epoll tokens.
//
// Normal events store a session id in epoll_event.data.u64.  The two highest
// u64 values are reserved for fds owned by the shard itself, so they can never
// collide with real session ids that start at 1 and grow upward.
pub const LISTEN_TOKEN = std.math.maxInt(u64);
const EVENT_TOKEN = std.math.maxInt(u64) - 1;
pub const write_idle_timeout_ns = 30 * std.time.ns_per_s;
pub const idle_scan_interval_ns = std.time.ns_per_s;
pub const completion_batch_capacity = 128;
pub const completion_record_budget = 512;
pub const completion_byte_budget = 4 * 1024 * 1024;
pub const DispatchResult = enum { pending, handled, closed };
pub const max_prepared_per_turn = 16;
pub const max_local_pending_retry_per_turn = 16;

// Per-turn fairness budget for one event-loop iteration. Every work
// class has a tested budget; crossing work is included and the remainder is
// left for the next turn (level-triggered epoll or a self-wake). The
// maintenance scan additionally keeps a cursor so a full sweep never restarts
// from the beginning.
pub const TurnBudget = struct {
    accept: usize = 64,
    // The per-wait epoll event array and the per-session read bound are NOT
    // fields here: the event array is the fixed `events: [128]` stack buffer
    // in `runUntilStopped` and the per-session read ceiling is
    // `Limits.read_budget_bytes` (enforced in `drainClientInput`). Duplicating
    // them here would create knobs that do nothing.
    read_bytes_aggregate: usize = 4 * 1024 * 1024,
    pipeline_redispatch: usize = 32,
    write_records: usize = 512,
    write_bytes: usize = 4 * 1024 * 1024,
    maintenance_sessions: usize = 256,
    prepared_starts: usize = max_prepared_per_turn,
    local_retry: usize = max_local_pending_retry_per_turn,
    completion_records: usize = completion_record_budget,
    completion_bytes: usize = completion_byte_budget,
};

// Per-turn running counters. Reset at the top of every loop iteration.
pub const TurnUsage = struct {
    read_bytes: usize = 0,
    write_records: usize = 0,
    write_bytes: usize = 0,
    pipeline_redispatch: usize = 0,
};

// Idle-buffer trim thresholds. These are not configurable: they are small
// hygiene bounds applied only to `.reading` keep-alive sessions whose buffers
// are already empty and whose last client activity is old. A session must be
// idle at least this long before its retained capacity is released.
pub const idle_trim_interval_ns = 30 * std.time.ns_per_s;
pub const read_buf_trim_capacity = 64 * 1024;
pub const output_trim_chunks = 32;

// A GatewayShard is a single-threaded execution shard: it owns the downstream
// network state AND the shard-local UpstreamTransport for one core.
//
// Each shard owns one SO_REUSEPORT listening socket, one epoll instance, one
// eventfd used as the preparation-worker doorbell, all accepted client sockets
// in its session table, and one shard-owned CURLM driving its upstream
// transfers. The normal request path never crosses a thread boundary: HTTP
// parse, auth, gateway/model/provider resolution, bounded inline preparation,
// curl admission, upstream I/O, and downstream delivery all run on this thread.
// Cross-thread work exists only for the slow preparation path (bodies above
// the inline threshold) and its completion delivery. Client sockets and the
// CURLM are never shared with another thread.
//
// One GatewayShard, one owner of shard-local state. The behavior is organized
// into responsibility areas under `src/net/shard/` (read path, write path,
// admission, upstream bridge, metrics); every one of those functions operates
// on `*GatewayShard` on this same thread. There is no additional locking,
// thread handoff, or hot-path allocation — this is code organization only.
pub const GatewayShard = struct {
    // Configurable downstream shard bounds. Server passes one copy to every
    // shard. Values follow Redis-style admission rather than unbounded growth.
    pub const Limits = struct {
        // Reject new accepted sessions once this many are live on one shard.
        max_clients_per_shard: usize = 65536,
        // Hard per-connection ceiling on queued output bytes. An enqueue that
        // would cross it closes the client_session.
        max_output_bytes_per_connection: usize = 64 * 1024 * 1024,
        // Aggregate per-shard ceiling on queued output bytes. Before an enqueue
        // that would cross it, the shard evicts the session holding the most
        // output until the enqueue fits.
        max_output_bytes_per_shard: usize = 256 * 1024 * 1024,
        // Max bytes `drainClientInput` accumulates per readable event before
        // yielding. Level-triggered epoll reports the remainder as a later
        // event, so this is a fairness bound, not request admission.
        read_budget_bytes: usize = 64 * 1024,
        // Close a `.reading` keep-alive session that has received no bytes for
        // this long. Zero disables the keep-alive idle close; the default is
        // 120 s via `KOSMOY_GATEWAY_READ_IDLE_TIMEOUT_SECONDS`.
        read_idle_timeout_ns: u64 = 120 * std.time.ns_per_s,
        // Close a `.reading` session holding a partial request frame (non-empty
        // `read_buf`) that has received no bytes for this long. Progress is
        // measured by bytes read, not wall-clock socket activity.
        read_progress_timeout_ns: u64 = 30 * std.time.ns_per_s,
        // Aggregate ceiling on retained downstream read capacity: the sum of
        // every live session's `read_buf.capacity`. Growth beyond the bound
        // closes the connection before the bytes are appended.
        max_read_capacity_bytes_per_shard: usize = 256 * 1024 * 1024,
        // Request bodies at or below this many bytes are prepared inline on the
        // owning shard thread (hybrid fastpath); larger bodies route to
        // independent preparation workers so unbounded JSON/alias work cannot
        // stall shard socket progress.
        inline_prepare_threshold_bytes: usize = 8 * 1024,
        // Absolute upstream deadline in milliseconds for every transfer on this
        // shard's transport. Range 1_000..900_000 is enforced by the
        // env parser; a timeout before the response head maps to 504, after
        // head to drain-close.
        upstream_deadline_ms: u32 = 120_000,
        // Per-compiled-upstream-target active transfer cap. One target
        // is one `ProviderCacheId` (generation, provider ordinal); a request
        // whose target is at this cap is queued in the bounded shard-local
        // pending list instead of starting. Must be <= `max_active_transfers`.
        isolation_active_cap: usize = 128,
        // Optional per-shard admission token rate in tokens/second for
        // forwarded requests. 0 disables the limiter (default); when
        // enabled, admission to the transport consumes one token.
        isolation_token_rate_per_second: u32 = 0,
        // One coherent per-turn fairness budget for the event loop.
        turn_budget: TurnBudget = .{},
    };
    id: types.ShardId,
    // Owned by the shard thread. Set by Server/harness before the transport is
    // created; used by the transport's event sink to deliver directly on this
    // thread.
    allocator: std.mem.Allocator = undefined,
    listen_fd: types.Fd = -1,
    epoll: epoll.Epoll = .{},
    event_fd: types.Fd = -1,
    next_session_id: types.SessionId = 1,
    sessions: client_session.ClientSessionTable = .{},
    // Session-table removals (tombstones) since its last rehash; see
    // `write_path.rehashFragmentedTables`.
    session_removals: usize = 0,
    stalled_sessions: std.ArrayListUnmanaged(types.SessionId) = .empty,
    // Live session ids in accept order. The maintenance scan walks this
    // bounded directory with a cursor instead of re-scanning the whole hash
    // map every second. Kept in sync by acceptConnections/closeSession.
    session_directory: std.ArrayListUnmanaged(types.SessionId) = .empty,
    // Persistent maintenance cursor into `session_directory`.
    idle_scan_cursor: usize = 0,
    // Sessions whose pipelined redispatch was deferred by the per-turn budget
    //. Drained at the top of the next loop turn.
    redispatch_pending: std.ArrayListUnmanaged(types.SessionId) = .empty,
    // Sessions with queued output awaiting the end-of-batch eager write
    // drain. Two buffers avoid aliasing: the flush drains one while new output
    // appends to the other.
    pending_writes: std.ArrayListUnmanaged(types.SessionId) = .empty,
    pending_writes_next: std.ArrayListUnmanaged(types.SessionId) = .empty,
    // Intrusive max-heap of sessions by queued output bytes; the eviction
    // victim for the shard output ceiling.
    output_heap: output_heap.OutputHeap = .{},
    // Aggregate bytes currently queued in session output, charged against
    // `limits.max_output_bytes_per_shard`.
    output_bytes: usize = 0,
    // Aggregate retained downstream read-buffer capacity across live sessions,
    // charged against `limits.max_read_capacity_bytes_per_shard`.
    read_capacity_bytes: usize = 0,
    // Optional admission token bucket; disabled when the configured
    // rate is zero. Shard-thread only.
    token_bucket: shard_admission.TokenBucket = .{},
    // Per-turn running counters; reset at the top of each loop turn.
    turn: TurnUsage = .{},
    completions: scheduler.CompletionQueue = .{},
    // One SPSC prepared lane per preparation worker. Preparation workers push
    // fully prepared requests here; this thread drains them into `transport`.
    prepared_inbox: queues.PreparedInbox = .{},
    // Bounded shard-local pending admission: prepared requests that could not
    // be admitted because the transport reached its 512-transfer cap. Owned and
    // mutated only by this thread; retried after every drainFinished.
    pending_local: std.ArrayListUnmanaged(queues.PreparedStart) = .empty,
    pending_local_bytes: usize = 0,
    // Shard-owned libcurl multi handle for this shard, fused with the
    // downstream socket context. Never shared across threads.
    transport: ?transport_mod.UpstreamTransport = null,
    // Atomic snapshot of `transport.activeCount()` published by the fused loop
    // after every curl turn, for cross-thread observers (tests, diagnostics).
    // Other threads never dereference the transport itself.
    active_count: std.atomic.Value(usize) = .init(0),
    preparation_pool: *scheduler.PreparationPool,
    authenticator: auth.Authenticator,
    limits: Limits = .{},
    stopping: std.atomic.Value(bool) = .init(false),
    epoll_mod_count: usize = 0,
    // Listener interest is removed while the process is out of descriptors
    // or kernel socket memory; the next maintenance tick re-arms it
    // (`read_path.pauseAccepting`).
    accept_paused: bool = false,
    // Number of accept pauses, published for tests and diagnostics.
    accept_pauses: std.atomic.Value(usize) = .init(0),
    // Per-request telemetry staging engine and this shard's bounded lane.
    metrics_engine: ?*memory.MetricsEngine = null,
    metrics_lane: usize = 0,
    auth_slot: ?*virtual_gateway.AuthSlot = null,

    pub fn init(id: types.ShardId, preparation_pool: *scheduler.PreparationPool, authenticator: auth.Authenticator, limits: Limits) GatewayShard {
        return .{ .id = id, .preparation_pool = preparation_pool, .authenticator = authenticator, .auth_slot = authenticator.slot, .limits = limits };
    }

    // Create this shard's UpstreamTransport with a sink that delivers curl events
    // directly on this thread. Must run after `setup` and before the thread
    // starts; the sink context is this shard.
    pub fn makeTransport(self: *GatewayShard, allocator: std.mem.Allocator) !void {
        self.transport = try transport_mod.UpstreamTransport.initWithLimits(allocator, .{ .context = self, .emitFn = shard_upstream.emitOnShard }, transport_mod.max_buffered_response_bytes_per_shard, self.limits.upstream_deadline_ms);
    }

    // Published snapshot of the shard's active transfer count. The transport
    // itself is thread-owned and must not be dereferenced cross-thread.
    pub fn activeTransferCount(self: *const GatewayShard) usize {
        return self.active_count.load(.acquire);
    }

    pub fn setup(self: *GatewayShard, allocator: std.mem.Allocator, address: SocketAddress) !void {
        self.listen_fd = try sys.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        // errdefer runs only if this function exits with an error.  It is the
        // Zig way to express "from now on, this resource must be cleaned up if a
        // later setup step fails" without hand-written goto cleanup blocks.
        errdefer {
            sys.close(self.listen_fd);
            self.listen_fd = -1;
        }

        try sys.setSockOptInt(self.listen_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, 1);
        // SO_REUSEPORT lets every shard bind the same address.  The kernel then
        // load-balances accepts across listening sockets, avoiding a single accept
        // lock or a handoff from one acceptor thread to many workers.
        try sys.setSockOptInt(self.listen_fd, linux.SOL.SOCKET, linux.SO.REUSEPORT, 1);
        try sys.bind(self.listen_fd, @ptrCast(&address.addr), address.len);
        try sys.listen(self.listen_fd, 128);

        self.epoll = try epoll.Epoll.init(linux.EPOLL.CLOEXEC);
        errdefer self.epoll.deinit();

        self.event_fd = try sys.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        errdefer {
            sys.close(self.event_fd);
            self.event_fd = -1;
        }

        try self.epoll.add(self.listen_fd, LISTEN_TOKEN, linux.EPOLL.IN);
        try self.epoll.add(self.event_fd, EVENT_TOKEN, linux.EPOLL.IN);
        // Fixed-max hot-path containers are preallocated at startup so an
        // allocator failure prevents startup instead of failing a mid-request
        // enqueue. Every structure below is bounded by
        // `max_clients_per_shard` (sessions) or a fixed admission bound. The
        // errdefer deinits the reached containers and resets them to their
        // empty states so a later `GatewayShard.deinit` (Server.run's defer)
        // never observes freed or `undefined` storage.
        errdefer {
            self.sessions.deinit(allocator);
            self.sessions = .empty;
            self.stalled_sessions.deinit(allocator);
            self.stalled_sessions = .empty;
            self.session_directory.deinit(allocator);
            self.session_directory = .empty;
            self.redispatch_pending.deinit(allocator);
            self.redispatch_pending = .empty;
            self.pending_writes.deinit(allocator);
            self.pending_writes = .empty;
            self.pending_writes_next.deinit(allocator);
            self.pending_writes_next = .empty;
            self.output_heap.deinit(allocator);
            self.pending_local.deinit(allocator);
            self.pending_local = .empty;
        }
        try self.sessions.ensureTotalCapacity(allocator, @intCast(self.limits.max_clients_per_shard));
        try self.stalled_sessions.ensureTotalCapacity(allocator, self.limits.max_clients_per_shard);
        try self.session_directory.ensureTotalCapacity(allocator, self.limits.max_clients_per_shard);
        try self.redispatch_pending.ensureTotalCapacity(allocator, self.limits.max_clients_per_shard);
        try self.pending_writes.ensureTotalCapacity(allocator, self.limits.max_clients_per_shard);
        try self.pending_writes_next.ensureTotalCapacity(allocator, self.limits.max_clients_per_shard);
        try self.output_heap.preallocate(allocator, self.limits.max_clients_per_shard);
        try self.pending_local.ensureTotalCapacity(allocator, scheduler.max_pending_admissions);
    }

    pub fn run(self: *GatewayShard, allocator: std.mem.Allocator) !void {
        return self.runUntilStopped(allocator, &self.stopping);
    }

    pub fn runUntilStopped(self: *GatewayShard, allocator: std.mem.Allocator, stopping: *const std.atomic.Value(bool)) !void {
        // Stack allocation, no heap traffic per epoll_wait.  128 is only the max
        // number of events returned per syscall, not the max number of clients.
        var events: [128]linux.epoll_event = undefined;
        var next_idle_scan = sys.monotonicNs() + idle_scan_interval_ns;
        if (self.auth_slot) |slot| _ = slot.adoptPending();
        // The fused loop has exactly one blocking call per iteration:
        // curl_multi_poll with the shard's epoll fd as the extra wait fd, so
        // any epoll readiness (clients, listener, preparation doorbell) wakes
        // the shard immediately. epoll_wait below is a nonblocking drain.
        const transport = if (self.transport) |*value| value else return error.TransportUnavailable;

        while (true) {
            // One turn: reset the per-turn fairness counters. The
            // maintenance cursor is deliberately NOT reset.
            self.turn = .{};
            const event_count = self.epoll.wait(&events, 0) catch |err| switch (err) {
                error.Interrupted, error.Again => continue,
                else => return err,
            };

            // Completions and prepared results are delivery/upstream work and
            // are processed before client reads/accepts in the same batch so a
            // burst of socket events cannot delay a ready response
            // (tail-latency priority).
            for (events[0..event_count]) |event| {
                if (event.data.u64 != EVENT_TOKEN) continue;
                // eventfd is a counter, not a queue of response objects. Draining
                // only clears the readiness notification; the actual completions
                // live in startup-allocated SPSC completion lanes.
                sys.drainEventFd(self.event_fd);
                self.preparation_pool.instrument.count("prep_eventfd_reads");
                if (self.auth_slot) |slot| _ = slot.adoptPending();
                if (stopping.load(.acquire)) return;
                _ = self.drainPreparationResults(allocator);
            }

            // Pipelined redispatches deferred by the per-turn budget run at the
            // start of the next turn. The buffered request lives in the
            // session's read buffer; no new socket event would re-fire it.
            self.drainPendingRedispatches(allocator);

            // Upstream pass: drive the fused transport and admit any work that
            // newly fits. drainFinished frees transfer slots; the local pending
            // list and the prepared lane are retried immediately after.
            transport.perform() catch |err| return err;
            transport.drainFinished();
            self.active_count.store(transport.activeCount(), .release);
            const retried = self.retryPendingUpstream(allocator);
            const prepared_progress = self.drainPreparedRequests(allocator);

            var read_budget_exhausted = false;
            for (events[0..event_count]) |event| {
                const token = event.data.u64;
                // The event loop handles shard-owned fds first, then client fd
                // errors, then readable/writable client sockets.  A session is
                // always in one of the states from client_session.zig, so read and
                // write readiness that arrives late can be ignored safely.
                if (token == LISTEN_TOKEN) {
                    try self.acceptConnections(allocator);
                } else if (token == EVENT_TOKEN) {
                    // Already handled in the completion pass above.
                } else if ((event.events & (linux.EPOLL.ERR | linux.EPOLL.HUP | linux.EPOLL.RDHUP)) != 0) {
                    self.closeSession(allocator, token);
                } else if ((event.events & linux.EPOLL.IN) != 0) {
                    // Aggregate read budget: after the session that crosses the
                    // ceiling, further read events wait for the next turn
                    // (level-triggered epoll keeps them ready).
                    if (self.turn.read_bytes >= self.limits.turn_budget.read_bytes_aggregate) {
                        read_budget_exhausted = true;
                        break;
                    }
                    self.drainClientInput(allocator, token);
                } else if ((event.events & linux.EPOLL.OUT) != 0) {
                    self.writeReady(allocator, token);
                }
            }
            const now = sys.monotonicNs();
            if (now >= next_idle_scan) {
                // A listener paused on descriptor exhaustion retries once per
                // maintenance tick; closes since the pause may have freed room.
                shard_read.resumeAccepting(self);
                self.idleScan(allocator, now);
                next_idle_scan = now + idle_scan_interval_ns;
            }
            // Tombstone upkeep: an O(1) check per turn, run here because no
            // session or heap entry pointer is live between passes.
            shard_write.rehashFragmentedTables(self);
            // Eager write drain (Redis-style: write replies before sleeping,
            // arm EPOLLOUT only when the kernel socket buffer rejects them).
            // Runs after every event batch so output produced by reads and
            // completions in this batch is written immediately instead of
            // waiting for a writable event and an extra epoll turn. The per-turn
            // write budget may leave sessions in `pending_writes` for the next
            // turn.
            if (self.pending_writes.items.len > 0 or self.pending_writes_next.items.len > 0)
                self.flushPendingOutputs(allocator);

            // Sleep decision: continue while events remain to drain or while a
            // queue still has work this thread can make progress on. When the
            // transport is saturated (no capacity to admit), block instead so curl
            // progress can free slots. adds a per-target cap: pending work
            // that cannot progress (its target is capped or the transport is
            // full) must not keep the loop spinning, so only actual progress and
            // pending doorbells continue the turn.
            const can_admit = self.canStartUpstreamTransfer();
            const completions_pending = self.completions.clearWakeAndRescan();
            const prepared_pending = self.prepared_inbox.clearWakeAndRescan() and can_admit;
            if (event_count > 0 or
                retried or
                prepared_progress or
                completions_pending or
                prepared_pending or
                self.redispatch_pending.items.len > 0 or
                self.pending_writes.items.len > 0 or
                self.pending_writes_next.items.len > 0 or
                read_budget_exhausted)
            {
                continue;
            }
            // The epoll fd is pollable on Linux; passing it to curl_multi_poll
            // merges the two event sources into one blocking call. Timeout
            // matches the pre-fusion worker cadence: 100 ms with active
            // transfers, 1 s idle.
            const timeout: c_int = if (transport.activeCount() > 0) 100 else 1000;
            _ = transport.poll(self.epoll.fd, timeout) catch |err| return err;
        }
    }

    pub fn deinit(self: *GatewayShard, allocator: std.mem.Allocator) void {
        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.token) |token| _ = self.preparation_pool.terminalizeBeforeTransport(token, .shard_teardown, .none);
            sys.close(entry.value_ptr.fd);
            entry.value_ptr.deinit(allocator);
        }
        self.sessions.deinit(allocator);
        self.stalled_sessions.deinit(allocator);
        self.session_directory.deinit(allocator);
        self.redispatch_pending.deinit(allocator);
        self.pending_writes.deinit(allocator);
        self.pending_writes_next.deinit(allocator);
        self.output_heap.deinit(allocator);
        self.completions.deinit(allocator);
        // Prepared starts and pending admissions are this thread's ownership.
        // PreparedInbox.deinit drains and frees its lanes; the local pending
        // list is freed here. The transport must die last: it owns transfers and
        // the connection cache.
        for (self.pending_local.items) |prepared_start| {
            _ = self.preparation_pool.terminalizeBeforeTransport(prepared_start.context.token, .shard_teardown, .{ .prepared = prepared_start });
        }
        self.pending_local.deinit(allocator);
        while (self.prepared_inbox.pop()) |prepared_start| {
            _ = self.preparation_pool.terminalizeBeforeTransport(prepared_start.context.token, .shard_teardown, .{ .prepared = prepared_start });
        }
        self.prepared_inbox.deinit(allocator);
        if (self.transport) |*transport| {
            const Visitor = struct {
                fn terminalize(context: *anyopaque, request_id_value: u64) void {
                    const pool: *scheduler.PreparationPool = @ptrCast(@alignCast(context));
                    _ = pool.terminalizeBeforeTransport(.{ .request_id = request_id_value, .preparer_id = 0 }, .shard_teardown, .none);
                }
            };
            transport.visitRequestIds(self.preparation_pool, Visitor.terminalize);
            transport.deinit();
            self.transport = null;
        }
        if (self.event_fd >= 0) sys.close(self.event_fd);
        self.epoll.deinit();
        if (self.listen_fd >= 0) sys.close(self.listen_fd);
    }

    pub fn initCompletionLanes(self: *GatewayShard, allocator: std.mem.Allocator, worker_count: usize) !void {
        try self.completions.init(allocator, worker_count);
    }

    pub fn stop(self: *GatewayShard) void {
        self.stopping.store(true, .release);
        sys.wake(self.event_fd);
    }

    // --- Responsibility-area wrappers -------------------------------------
    //
    // The behavior behind every wrapper lives in `src/net/shard/` and operates
    // on `*GatewayShard` on this thread. Wrappers keep the event loop and the
    // tests reading `self.method(...)` while the bodies stay near their peers.

    fn acceptConnections(self: *GatewayShard, allocator: std.mem.Allocator) !void {
        return shard_read.acceptConnections(self, allocator);
    }

    fn drainClientInput(self: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId) void {
        shard_read.drainClientInput(self, allocator, session_id);
    }

    fn writeReady(self: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId) void {
        shard_read.writeReady(self, allocator, session_id);
    }

    fn flushClientOutput(self: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, session: *client_session.ClientSession) void {
        shard_read.flushClientOutput(self, allocator, session_id, session);
    }

    fn drainPreparationResults(self: *GatewayShard, allocator: std.mem.Allocator) bool {
        return shard_upstream.drainPreparationResults(self, allocator);
    }

    fn drainPendingRedispatches(self: *GatewayShard, allocator: std.mem.Allocator) void {
        // Deferred pipelined redispatches. Appends only happen from
        // flushClientOutput, which never runs inside this drain, so iterating
        // the cleared slice is safe (mirrors the pending_writes buffer swap).
        const ids = self.redispatch_pending.items;
        self.redispatch_pending.items.len = 0;
        for (ids) |session_id| {
            const session = self.sessions.getPtr(session_id) orelse continue;
            session.redispatch_queued = false;
            if (session.state != .reading) continue;
            if (shard_read.beginRequest(self, allocator, session_id) == .pending) {
                // The deferred frame is still incomplete: re-arm read interest
                // so the pipelined tail firing EPOLLIN is observed. The park
                // that queued this redispatch may have left EPOLLOUT armed
                // (an EAGAIN'd write in the same drain); without this re-arm
                // the tail stalls and the always-writable socket keeps the
                // level-triggered EPOLLOUT busy-spinning the shard.
                const reading_session = self.sessions.getPtr(session_id) orelse continue;
                if (reading_session.state == .reading)
                    self.setInterest(reading_session, session_id, .reading) catch self.closeSession(allocator, session_id);
            }
        }
    }

    fn deliverPreparationCompletion(self: *GatewayShard, allocator: std.mem.Allocator, completion: scheduler.Completion) void {
        shard_upstream.deliverPreparationCompletion(self, allocator, completion);
    }

    fn onUpstreamEvent(self: *GatewayShard, allocator: std.mem.Allocator, context: messages.RequestContext, event: messages.EventData, m_metrics: ?*memory.RequestMetrics) void {
        shard_upstream.onUpstreamEvent(self, allocator, context, event, m_metrics);
    }

    fn commitTerminal(self: *GatewayShard, allocator: std.mem.Allocator, session: *client_session.ClientSession, session_id: types.SessionId, chunk: ?client_session.OutputChunk, keep_alive: ?bool) void {
        shard_write.commitTerminal(self, allocator, session, session_id, chunk, keep_alive);
    }

    fn failBeforeHead(self: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, keep_alive: bool) void {
        shard_write.failBeforeHead(self, allocator, session_id, keep_alive);
    }

    fn beginRequest(self: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId) DispatchResult {
        return shard_read.beginRequest(self, allocator, session_id);
    }

    fn prepareAndStartUpstream(self: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, session: *client_session.ClientSession, gateway: virtual_gateway.Handle, body: forwarding.OwnedBody, keep_alive: bool) DispatchResult {
        return shard_read.prepareAndStartUpstream(self, allocator, session_id, session, gateway, body, keep_alive);
    }

    fn onTransportEvent(self: *GatewayShard, context: messages.RequestContext, event: messages.EventData, m_metrics: ?*memory.RequestMetrics) void {
        shard_upstream.onTransportEvent(self, context, event, m_metrics);
    }

    fn authenticateCompleteHead(self: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, session: *client_session.ClientSession) DispatchResult {
        return shard_read.authenticateCompleteHead(self, allocator, session_id, session);
    }

    fn releaseStreamCredit(self: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, session: *client_session.ClientSession, released: client_session.ReleasedCredit) bool {
        return shard_write.releaseStreamCredit(self, allocator, session_id, session, released);
    }

    fn queueOutputFlush(self: *GatewayShard, allocator: std.mem.Allocator, session: *client_session.ClientSession, session_id: types.SessionId) void {
        shard_write.queueOutputFlush(self, allocator, session, session_id);
    }

    fn flushPendingOutputs(self: *GatewayShard, allocator: std.mem.Allocator) void {
        shard_write.flushPendingOutputs(self, allocator);
    }

    fn enqueueOutput(self: *GatewayShard, allocator: std.mem.Allocator, session: *client_session.ClientSession, session_id: types.SessionId, chunk: client_session.OutputChunk) !void {
        return shard_write.enqueueOutput(self, allocator, session, session_id, chunk);
    }

    fn closeSession(self: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId) void {
        shard_write.closeSession(self, allocator, session_id);
    }

    fn idleScan(self: *GatewayShard, allocator: std.mem.Allocator, now_ns: u64) void {
        shard_write.idleScan(self, allocator, now_ns);
    }

    fn canStartUpstreamTransfer(self: *const GatewayShard) bool {
        return shard_admission.canStartUpstreamTransfer(self);
    }

    fn retryPendingUpstream(self: *GatewayShard, allocator: std.mem.Allocator) bool {
        return shard_admission.retryPendingUpstream(self, allocator);
    }

    fn drainPreparedRequests(self: *GatewayShard, allocator: std.mem.Allocator) bool {
        return shard_admission.drainPreparedRequests(self, allocator);
    }

    fn isPreparationCancelled(self: *GatewayShard, request_id: u64) bool {
        return shard_admission.isPreparationCancelled(self, request_id);
    }

    fn tryStartUpstreamTransfer(self: *GatewayShard, allocator: std.mem.Allocator, prepared_start: queues.PreparedStart) void {
        shard_admission.tryStartUpstreamTransfer(self, allocator, prepared_start);
    }

    fn queuePendingUpstream(self: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, keep_alive: bool, client_protocol: messages.ClientProtocol, prepared_start: queues.PreparedStart) void {
        shard_admission.queuePendingUpstream(self, allocator, session_id, keep_alive, client_protocol, prepared_start);
    }

    fn removePendingUpstream(self: *GatewayShard, allocator: std.mem.Allocator, request_id: u64) bool {
        return shard_admission.removePendingUpstream(self, allocator, request_id);
    }

    fn releaseTerminalIdentity(self: *GatewayShard, context: messages.RequestContext) void {
        shard_admission.releaseTerminalIdentity(self, context);
    }

    fn beginInlineMetrics(self: *GatewayShard, gateway: virtual_gateway.Handle, body_len: usize, keep_alive: bool) ?*memory.RequestMetrics {
        return shard_admission.beginInlineMetrics(self, gateway, body_len, keep_alive);
    }

    fn acceptMetrics(session: *client_session.ClientSession, m_metrics: ?*memory.RequestMetrics) void {
        shard_metrics.acceptMetrics(session, m_metrics);
    }

    fn finalizeMetrics(self: *GatewayShard, session: *client_session.ClientSession) void {
        shard_metrics.finalizeMetrics(self, session);
    }

    fn recordLocalFailure(self: *GatewayShard, allocator: std.mem.Allocator, session: *client_session.ClientSession, outcome: memory.Outcome, status: u16) void {
        shard_metrics.recordLocalFailure(self, allocator, session, outcome, status);
    }

    fn finalizeCloseMetrics(self: *GatewayShard, allocator: std.mem.Allocator, session: *client_session.ClientSession) void {
        shard_metrics.finalizeCloseMetrics(self, allocator, session);
    }

    inline fn armReading(self: *GatewayShard, session: *client_session.ClientSession, session_id: types.SessionId) !void {
        // Small wrappers are marked inline so the call boundary disappears in hot
        // builds while keeping event-loop code readable.
        return shard_read.armReading(self, session, session_id);
    }

    inline fn setInterest(self: *GatewayShard, session: *client_session.ClientSession, session_id: types.SessionId, interest: client_session.EpollInterest) !void {
        return shard_read.setInterest(self, session, session_id, interest);
    }
};

test "epoll interest changes only on output transitions" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{});
    shard.epoll = try epoll.Epoll.init(linux.EPOLL.CLOEXEC);
    defer shard.deinit(std.testing.allocator);

    const fd = try sys.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = fd });
    const session = shard.sessions.getPtr(1).?;
    try shard.armReading(session, 1);

    try shard.setInterest(session, 1, .reading);
    try std.testing.expectEqual(@as(usize, 0), shard.epoll_mod_count);
    try shard.setInterest(session, 1, .writing);
    try shard.setInterest(session, 1, .writing);
    try shard.setInterest(session, 1, .writing);
    try std.testing.expectEqual(@as(usize, 1), shard.epoll_mod_count);
    try shard.setInterest(session, 1, .paused);
    try shard.setInterest(session, 1, .paused);
    try shard.setInterest(session, 1, .reading);
    try std.testing.expectEqual(@as(usize, 3), shard.epoll_mod_count);
}

test "eager flush writes queued output without arming EPOLLOUT" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{});
    shard.epoll = try epoll.Epoll.init(linux.EPOLL.CLOEXEC);
    defer shard.deinit(std.testing.allocator);
    // The output heap is preallocated by `setup` in production; tests
    // that bypass setup must honor that contract before enqueueing output.
    try shard.output_heap.preallocate(std.testing.allocator, 64);
    try shard.pending_writes.ensureTotalCapacity(std.testing.allocator, 64);
    try shard.pending_writes_next.ensureTotalCapacity(std.testing.allocator, 64);

    var pair: [2]i32 = undefined;
    const rc = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &pair);
    if (linux.errno(rc) != .SUCCESS) return error.SocketPairFailed;
    defer _ = linux.close(pair[0]);

    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = pair[1] });
    const session = shard.sessions.getPtr(1).?;
    try shard.armReading(session, 1);
    try std.testing.expectEqual(@as(usize, 0), shard.pending_writes.items.len);

    const body = "GET /status HTTP/1.1\r\n\r\n";
    shard.enqueueOutput(std.testing.allocator, session, 1, .owned(try std.testing.allocator.dupe(u8, body), 0)) catch unreachable;
    shard.queueOutputFlush(std.testing.allocator, session, 1);
    try std.testing.expectEqual(@as(usize, 1), shard.pending_writes.items.len);
    // The eager drain must not have armed EPOLLOUT: no writable MOD was issued
    // before the flush ran.
    try std.testing.expectEqual(.reading, session.epoll_interest);

    shard.flushPendingOutputs(std.testing.allocator);
    try std.testing.expect(session.currentOutput() == null);
    try std.testing.expectEqual(@as(usize, 0), shard.output_bytes);

    var read_buf: [64]u8 = undefined;
    const read_len = sys.read(pair[0], &read_buf) catch 0;
    try std.testing.expectEqualStrings(body, read_buf[0..read_len]);
}

test "completion fairness yields to eager writes at record and byte budgets" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{});
    try shard.initCompletionLanes(std.testing.allocator, 3);
    defer shard.deinit(std.testing.allocator);
    // The output heap is preallocated by `setup` in production; tests
    // that bypass setup must honor that contract before enqueueing output.
    try shard.output_heap.preallocate(std.testing.allocator, 64);
    try shard.pending_writes.ensureTotalCapacity(std.testing.allocator, 64);
    try shard.pending_writes_next.ensureTotalCapacity(std.testing.allocator, 64);

    for (0..completion_record_budget + 1) |index| {
        _ = try shard.completions.push(index % 3, .{
            .context = .{ .token = .{ .request_id = index + 1, .preparer_id = @intCast(index % 3) }, .shard_id = 1, .session_id = index + 1, .keep_alive = false },
            .result = .{ .err = error.TestCompletion },
        });
    }
    _ = shard.drainPreparationResults(std.testing.allocator);
    try std.testing.expect(!shard.completions.isEmpty());
    _ = shard.drainPreparationResults(std.testing.allocator);
    try std.testing.expect(shard.completions.isEmpty());

    var pair: [2]i32 = undefined;
    const rc = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &pair);
    if (linux.errno(rc) != .SUCCESS) return error.SocketPairFailed;
    defer _ = linux.close(pair[0]);
    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = pair[1] });
    const session = shard.sessions.getPtr(1).?;
    const eager = "eager between completion drains";
    try shard.enqueueOutput(std.testing.allocator, session, 1, .owned(try std.testing.allocator.dupe(u8, eager), 0));
    shard.queueOutputFlush(std.testing.allocator, session, 1);

    const one_mib = 1024 * 1024;
    for (0..5) |index| {
        _ = try shard.completions.push(0, .{
            .context = .{ .token = .{ .request_id = 1000 + index, .preparer_id = 0 }, .shard_id = 1, .session_id = 1000 + index, .keep_alive = false },
            .result = .{ .response = try std.testing.allocator.alloc(u8, one_mib) },
        });
    }
    _ = shard.drainPreparationResults(std.testing.allocator);
    try std.testing.expect(!shard.completions.isEmpty());
    shard.flushPendingOutputs(std.testing.allocator);
    var read_buf: [64]u8 = undefined;
    const read_len = try sys.read(pair[0], &read_buf);
    try std.testing.expectEqualStrings(eager, read_buf[0..read_len]);
    _ = shard.drainPreparationResults(std.testing.allocator);
    try std.testing.expect(shard.completions.isEmpty());
}

test "output budget closes the session above the per-connection ceiling" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{ .max_output_bytes_per_connection = 10, .max_output_bytes_per_shard = 1 << 30 });
    defer shard.deinit(std.testing.allocator);

    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = -1 });
    const session = shard.sessions.getPtr(1).?;
    try std.testing.expectError(error.OutputBudgetExceeded, shard.enqueueOutput(std.testing.allocator, session, 1, .owned(try std.testing.allocator.dupe(u8, "longer than ten bytes"), 0)));
    try std.testing.expectEqual(@as(usize, 0), session.output_bytes);
    try std.testing.expectEqual(@as(usize, 0), shard.output_bytes);
}

test "output budget evicts the largest holder for the shard ceiling" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{ .max_output_bytes_per_connection = 1 << 20, .max_output_bytes_per_shard = 25 });
    defer shard.deinit(std.testing.allocator);
    // The output heap is preallocated by `setup` in production; tests
    // that bypass setup must honor that contract before enqueueing output.
    try shard.output_heap.preallocate(std.testing.allocator, 64);
    try shard.pending_writes.ensureTotalCapacity(std.testing.allocator, 64);
    try shard.pending_writes_next.ensureTotalCapacity(std.testing.allocator, 64);

    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = -1 });
    try shard.sessions.put(std.testing.allocator, 2, .{ .fd = -1 });
    const first = shard.sessions.getPtr(1).?;
    const second = shard.sessions.getPtr(2).?;

    const twenty = try std.testing.allocator.dupe(u8, "01234567890123456789");
    try shard.enqueueOutput(std.testing.allocator, first, 1, .owned(twenty, 0));
    try std.testing.expectEqual(@as(usize, 20), shard.output_bytes);

    const ten = try std.testing.allocator.dupe(u8, "0123456789");
    try shard.enqueueOutput(std.testing.allocator, second, 2, .owned(ten, 0));
    // The second enqueue (20 + 10 > 25) evicted session 1, the largest
    // holder, then succeeded within the remaining budget.
    try std.testing.expectEqual(@as(usize, 10), shard.output_bytes);
    try std.testing.expect(shard.sessions.get(1) == null);
    try std.testing.expect(shard.sessions.get(2) != null);
}

test "output eviction keeps the offender's heap entry so the largest holder stays evictable" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{ .max_output_bytes_per_connection = 1 << 20, .max_output_bytes_per_shard = 25 });
    defer shard.deinit(std.testing.allocator);
    try shard.output_heap.preallocate(std.testing.allocator, 64);
    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = -1 });
    try shard.sessions.put(std.testing.allocator, 2, .{ .fd = -1 });
    try shard.sessions.put(std.testing.allocator, 3, .{ .fd = -1 });

    try shard.enqueueOutput(std.testing.allocator, shard.sessions.getPtr(1).?, 1, .owned(try std.testing.allocator.dupe(u8, "0123456789"), 0));
    try shard.enqueueOutput(std.testing.allocator, shard.sessions.getPtr(2).?, 2, .owned(try std.testing.allocator.dupe(u8, "012345678901"), 0));
    // Session 2, already the largest holder (12), enqueues 5 more: 22 + 5 >
    // 25. Its own provisional entry tops the heap and is set aside; session 1
    // is evicted and session 2 keeps an exact heap entry.
    try shard.enqueueOutput(std.testing.allocator, shard.sessions.getPtr(2).?, 2, .owned(try std.testing.allocator.dupe(u8, "01234"), 0));
    try std.testing.expect(shard.sessions.get(1) == null);
    try std.testing.expectEqual(@as(usize, 17), shard.sessions.get(2).?.output_bytes);
    try std.testing.expectEqual(@as(usize, 1), shard.output_heap.count());
    try std.testing.expectEqual(output_heap.Entry{ .output_bytes = 17, .session_id = 2 }, shard.output_heap.peekMax().?);

    // Session 3 enqueues 10: 17 + 10 > 25. Evicting session 2, the largest
    // holder, makes room; the innocent enqueue succeeds.
    try shard.enqueueOutput(std.testing.allocator, shard.sessions.getPtr(3).?, 3, .owned(try std.testing.allocator.dupe(u8, "0123456789"), 0));
    try std.testing.expect(shard.sessions.get(2) == null);
    try std.testing.expectEqual(@as(usize, 10), shard.sessions.get(3).?.output_bytes);
    try std.testing.expectEqual(@as(usize, 10), shard.output_bytes);
    try std.testing.expectEqual(output_heap.Entry{ .output_bytes = 10, .session_id = 3 }, shard.output_heap.peekMax().?);
}

test "rejected output enqueue restores the offender's exact heap entry" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{ .max_output_bytes_per_connection = 1 << 20, .max_output_bytes_per_shard = 25 });
    defer shard.deinit(std.testing.allocator);
    try shard.output_heap.preallocate(std.testing.allocator, 64);
    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = -1 });

    try shard.enqueueOutput(std.testing.allocator, shard.sessions.getPtr(1).?, 1, .owned(try std.testing.allocator.dupe(u8, "0123456789"), 0));
    // 10 + 20 > 25 and there is no other holder to evict.
    try std.testing.expectError(error.OutputBudgetExceeded, shard.enqueueOutput(std.testing.allocator, shard.sessions.getPtr(1).?, 1, .owned(try std.testing.allocator.dupe(u8, "01234567890123456789"), 0)));
    try std.testing.expectEqual(@as(usize, 10), shard.sessions.get(1).?.output_bytes);
    try std.testing.expectEqual(output_heap.Entry{ .output_bytes = 10, .session_id = 1 }, shard.output_heap.peekMax().?);
}

test "idle scan closes read-idle reading sessions only" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{ .read_idle_timeout_ns = 1000 });
    defer shard.deinit(std.testing.allocator);

    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = -1, .last_read_ns = 500 });
    try shard.sessions.put(std.testing.allocator, 2, .{ .fd = -1, .state = .queued, .last_read_ns = 500 });
    try shard.sessions.put(std.testing.allocator, 3, .{ .fd = -1, .last_read_ns = 9500 });
    try shard.session_directory.append(std.testing.allocator, 1);
    try shard.session_directory.append(std.testing.allocator, 2);
    try shard.session_directory.append(std.testing.allocator, 3);
    shard.sessions.getPtr(1).?.directory_index = 0;
    shard.sessions.getPtr(2).?.directory_index = 1;
    shard.sessions.getPtr(3).?.directory_index = 2;

    shard.idleScan(std.testing.allocator, 10000);
    // ClientSession 1 is a `.reading` session idle past the timeout. ClientSession 2
    // is queued (awaiting upstream) and is deliberately not subject to the
    // read-idle close. ClientSession 3 has fresh activity.
    try std.testing.expect(shard.sessions.get(1) == null);
    try std.testing.expect(shard.sessions.get(2) != null);
    try std.testing.expect(shard.sessions.get(3) != null);
}

test "idle scan trims idle keep-alive buffer capacity" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{});
    defer shard.deinit(std.testing.allocator);

    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = -1, .last_read_ns = 0 });
    try shard.session_directory.append(std.testing.allocator, 1);
    shard.sessions.getPtr(1).?.directory_index = 0;
    const session = shard.sessions.getPtr(1).?;
    const big = try std.testing.allocator.alloc(u8, 128 * 1024);
    defer std.testing.allocator.free(big);
    try session.read_buf.appendSlice(std.testing.allocator, big);
    // Simulate a fully consumed keep-alive request: length zero, capacity retained.
    session.read_buf.items.len = 0;
    session.output.ensureTotalCapacity(std.testing.allocator, 64) catch unreachable;
    try std.testing.expect(session.read_buf.capacity > 64 * 1024);
    try std.testing.expect(session.output.capacity > 32);

    // Fresh activity: nothing is trimmed.
    session.last_read_ns = sys.monotonicNs();
    shard.idleScan(std.testing.allocator, sys.monotonicNs());
    try std.testing.expect(session.read_buf.capacity > 64 * 1024);

    // Idle past the trim interval: retained capacity is released.
    session.last_read_ns = sys.monotonicNs() -| 2 * idle_trim_interval_ns;
    shard.idleScan(std.testing.allocator, sys.monotonicNs());
    try std.testing.expectEqual(@as(usize, 0), session.read_buf.capacity);
    try std.testing.expectEqual(@as(usize, 0), session.output.capacity);
}

test "accept budget also bounds rejected connections at the client ceiling" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{ .max_clients_per_shard = 2 });
    shard.limits.turn_budget.accept = 2;
    shard.epoll = try epoll.Epoll.init(linux.EPOLL.CLOEXEC);
    defer shard.deinit(std.testing.allocator);

    const listen_fd = try sys.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    defer sys.close(listen_fd);
    try sys.setSockOptInt(listen_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, 1);
    const bind_addr = SocketAddress.anyIpv4(0);
    try sys.bind(listen_fd, @ptrCast(&bind_addr.addr), bind_addr.len);
    try sys.listen(listen_fd, 16);
    var sockaddr: linux.sockaddr.in = undefined;
    var sockaddr_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    if (linux.getsockname(listen_fd, @ptrCast(&sockaddr), &sockaddr_len) != 0) return error.GetSockNameFailed;
    const port = std.mem.bigToNative(u16, sockaddr.port);
    shard.listen_fd = listen_fd;

    var clients: [6]i32 = undefined;
    for (&clients) |*client| {
        const raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(raw) != .SUCCESS) return error.ConnectFailed;
        client.* = @intCast(raw);
        var addr = linux.sockaddr.in{
            .family = linux.AF.INET,
            .port = std.mem.nativeToBig(u16, port),
            .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
            .zero = [_]u8{0} ** 8,
        };
        const rc = linux.connect(client.*, @ptrCast(&addr), @sizeOf(linux.sockaddr.in));
        if (linux.errno(rc) != .SUCCESS) return error.ConnectFailed;
    }
    defer for (clients) |fd| sys.close(fd);

    // One turn admits at most the accept budget; the listener stays readable.
    shard.acceptConnections(std.testing.allocator) catch unreachable;
    try std.testing.expectEqual(@as(usize, 2), shard.sessions.count());
    shard.acceptConnections(std.testing.allocator) catch unreachable;
    try std.testing.expectEqual(@as(usize, 2), shard.sessions.count());
    // The second turn rejected two clients; two more remain in the backlog.
    var listener_poll = [_]linux.pollfd{.{ .fd = listen_fd, .events = linux.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), linux.poll(&listener_poll, 1, 0));
    try shard.acceptConnections(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), linux.poll(&listener_poll, 1, 0));
}

test "accept registration failure drops one client and yields admission" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{ .max_clients_per_shard = 16 });
    // No epoll instance: every client registration fails, standing in for
    // ENOMEM or ENOSPC at the epoll watch limit.
    defer shard.deinit(std.testing.allocator);

    shard.listen_fd = try sys.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    try sys.setSockOptInt(shard.listen_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, 1);
    const bind_addr = SocketAddress.anyIpv4(0);
    try sys.bind(shard.listen_fd, @ptrCast(&bind_addr.addr), bind_addr.len);
    try sys.listen(shard.listen_fd, 16);
    var sockaddr: linux.sockaddr.in = undefined;
    var sockaddr_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    if (linux.getsockname(shard.listen_fd, @ptrCast(&sockaddr), &sockaddr_len) != 0) return error.GetSockNameFailed;

    var clients: [2]i32 = undefined;
    for (&clients) |*client| {
        const raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(raw) != .SUCCESS) return error.ConnectFailed;
        client.* = @intCast(raw);
        var addr = linux.sockaddr.in{
            .family = linux.AF.INET,
            .port = sockaddr.port,
            .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
            .zero = [_]u8{0} ** 8,
        };
        const rc = linux.connect(client.*, @ptrCast(&addr), @sizeOf(linux.sockaddr.in));
        if (linux.errno(rc) != .SUCCESS) return error.ConnectFailed;
    }
    defer for (clients) |fd| sys.close(fd);

    // A broken epoll fd also prevents pausing its listener, but one turn must
    // still yield after one failed registration rather than drain the backlog.
    try shard.acceptConnections(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), shard.sessions.count());
    try std.testing.expectEqual(@as(usize, 0), shard.session_directory.items.len);
    var pending = [_]linux.pollfd{.{ .fd = clients[1], .events = linux.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 0), linux.poll(&pending, 1, 0));
    try shard.acceptConnections(std.testing.allocator);
    for (clients) |fd| {
        var byte: [1]u8 = undefined;
        const rc = linux.read(fd, &byte, byte.len);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        try std.testing.expectEqual(@as(usize, 0), rc);
    }
}

test "session churn rehashes the session table before tombstones fill it" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{ .max_clients_per_shard = 64 });
    defer shard.deinit(std.testing.allocator);
    // Production sizing from `setup`: the table never grows afterwards.
    try shard.sessions.ensureTotalCapacity(std.testing.allocator, 64);
    try shard.output_heap.preallocate(std.testing.allocator, 64);
    const capacity: usize = shard.sessions.capacity();

    // Long-lived keep-alive clients plus one short connection per loop turn,
    // each with a fresh monotonic id.
    for (1..17) |index| try shard.sessions.put(std.testing.allocator, @intCast(index), .{ .fd = -1 });
    var session_id: types.SessionId = 17;
    for (0..20_000) |_| {
        shard.sessions.putAssumeCapacity(session_id, .{ .fd = -1 });
        shard.closeSession(std.testing.allocator, session_id);
        session_id += 1;
        shard_write.rehashFragmentedTables(&shard);
    }
    try std.testing.expect(tombstones.freeSlots(shard.sessions) >= (capacity - shard.sessions.count()) * 3 / 4);
    try std.testing.expectEqual(@as(u32, 16), shard.sessions.count());
    for (1..17) |index| try std.testing.expect(shard.sessions.get(@intCast(index)) != null);
}

test "write drain budget defers remaining sessions to the next turn" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{});
    shard.limits.turn_budget.write_records = 1;
    shard.epoll = try epoll.Epoll.init(linux.EPOLL.CLOEXEC);
    defer shard.deinit(std.testing.allocator);
    // The output heap is preallocated by `setup` in production; tests
    // that bypass setup must honor that contract before enqueueing output.
    try shard.output_heap.preallocate(std.testing.allocator, 64);
    try shard.pending_writes.ensureTotalCapacity(std.testing.allocator, 64);
    try shard.pending_writes_next.ensureTotalCapacity(std.testing.allocator, 64);

    var pair_one: [2]i32 = undefined;
    const rc1 = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &pair_one);
    if (linux.errno(rc1) != .SUCCESS) return error.SocketPairFailed;
    defer _ = linux.close(pair_one[0]);
    var pair_two: [2]i32 = undefined;
    const rc2 = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &pair_two);
    if (linux.errno(rc2) != .SUCCESS) return error.SocketPairFailed;
    defer _ = linux.close(pair_two[0]);

    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = pair_one[1] });
    try shard.sessions.put(std.testing.allocator, 2, .{ .fd = pair_two[1] });
    const first = shard.sessions.getPtr(1).?;
    const second = shard.sessions.getPtr(2).?;
    try shard.armReading(first, 1);
    try shard.armReading(second, 2);
    try shard.enqueueOutput(std.testing.allocator, first, 1, .owned(try std.testing.allocator.dupe(u8, "one"), 0));
    try shard.enqueueOutput(std.testing.allocator, first, 1, .owned(try std.testing.allocator.dupe(u8, "two"), 0));
    try shard.enqueueOutput(std.testing.allocator, second, 2, .owned(try std.testing.allocator.dupe(u8, "three"), 0));
    shard.queueOutputFlush(std.testing.allocator, first, 1);
    shard.queueOutputFlush(std.testing.allocator, second, 2);

    shard.flushPendingOutputs(std.testing.allocator);
    // Session 1 released two records and crossed the one-record budget; session
    // 2 was swapped back into the ingress list for the next turn.
    try std.testing.expectEqual(@as(usize, 1), shard.pending_writes.items.len);
    try std.testing.expect(second.pending_write);
    try std.testing.expect(!first.pending_write);

    shard.turn = .{};
    shard.flushPendingOutputs(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), shard.pending_writes.items.len);
    try std.testing.expect(!second.pending_write);
}

test "maintenance scan is budgeted and keeps its cursor" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{ .read_idle_timeout_ns = 1000 });
    shard.limits.turn_budget.maintenance_sessions = 2;
    defer shard.deinit(std.testing.allocator);

    for (0..5) |index| {
        const session_id: types.SessionId = @intCast(index + 1);
        try shard.sessions.put(std.testing.allocator, session_id, .{ .fd = -1, .last_read_ns = 1 });
        try shard.session_directory.append(std.testing.allocator, session_id);
        shard.sessions.getPtr(session_id).?.directory_index = @intCast(index);
    }
    // First turn examines exactly two sessions (the budget); the cursor moves.
    shard.idleScan(std.testing.allocator, 10_000);
    try std.testing.expectEqual(@as(usize, 3), shard.sessions.count());
    try std.testing.expectEqual(@as(usize, 2), shard.idle_scan_cursor);
    // The scan resumes from the cursor, never restarting the full sweep.
    shard.idleScan(std.testing.allocator, 10_000);
    try std.testing.expectEqual(@as(usize, 1), shard.sessions.count());
    shard.idleScan(std.testing.allocator, 10_000);
    try std.testing.expectEqual(@as(usize, 0), shard.sessions.count());
    try std.testing.expectEqual(@as(usize, 0), shard.idle_scan_cursor);
}

test "read capacity meter charges growth and releases on close and overflow" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{ .max_read_capacity_bytes_per_shard = 1024 });
    shard.epoll = try epoll.Epoll.init(linux.EPOLL.CLOEXEC);
    defer shard.deinit(std.testing.allocator);
    // The output heap is preallocated by `setup` in production; tests
    // that bypass setup must honor that contract before enqueueing output.
    try shard.output_heap.preallocate(std.testing.allocator, 64);
    try shard.pending_writes.ensureTotalCapacity(std.testing.allocator, 64);
    try shard.pending_writes_next.ensureTotalCapacity(std.testing.allocator, 64);

    var pair: [2]i32 = undefined;
    const rc = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &pair);
    if (linux.errno(rc) != .SUCCESS) return error.SocketPairFailed;
    defer _ = linux.close(pair[0]);
    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = pair[1] });
    const session = shard.sessions.getPtr(1).?;
    try shard.armReading(session, 1);

    const bytes = "GET /status HTTP/1.1\r\n\r\n";
    _ = sys.write(pair[0], bytes) catch unreachable;
    shard.drainClientInput(std.testing.allocator, 1);
    try std.testing.expect(shard.read_capacity_bytes > 0);
    try std.testing.expectEqual(shard.read_capacity_bytes, session.read_buf.capacity);

    // Close releases the meter.
    shard.closeSession(std.testing.allocator, 1);
    try std.testing.expectEqual(@as(usize, 0), shard.read_capacity_bytes);

    // A growth beyond the shard ceiling closes the connection before append.
    var second_pair: [2]i32 = undefined;
    const rc2 = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &second_pair);
    if (linux.errno(rc2) != .SUCCESS) return error.SocketPairFailed;
    defer _ = linux.close(second_pair[0]);
    try shard.sessions.put(std.testing.allocator, 2, .{ .fd = second_pair[1] });
    const limited = shard.sessions.getPtr(2).?;
    try shard.armReading(limited, 2);
    shard.limits.max_read_capacity_bytes_per_shard = 4;
    const big = "0123456789abcdef0123456789abcdef";
    _ = sys.write(second_pair[0], big) catch unreachable;
    shard.drainClientInput(std.testing.allocator, 2);
    try std.testing.expect(shard.sessions.get(2) == null);
    try std.testing.expectEqual(@as(usize, 0), shard.read_capacity_bytes);
}

test "large frame detachment replaces the read capacity charge with pipelined suffix capacity" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{ .max_read_capacity_bytes_per_shard = 32 });
    defer shard.deinit(std.testing.allocator);
    var session = client_session.ClientSession{ .fd = -1 };
    try session.read_buf.appendSlice(std.testing.allocator, "headlarge-bodytail");
    const old_capacity = session.read_buf.capacity;
    shard.read_capacity_bytes = old_capacity;
    const suffix_len = "tail".len;
    try std.testing.expect(suffix_len <= shard.limits.max_read_capacity_bytes_per_shard - (shard.read_capacity_bytes - old_capacity));
    const retained = try std.testing.allocator.alloc(u8, suffix_len);
    const detached = session.extractFrameBody("headlarge-body".len, "head".len, retained);
    shard.read_capacity_bytes = shard.read_capacity_bytes - old_capacity + session.read_buf.capacity;
    try std.testing.expectEqual(suffix_len, shard.read_capacity_bytes);
    try std.testing.expectEqualStrings("large-body", detached.bytes);
    try std.testing.expectEqualStrings("tail", session.read_buf.items);
    std.testing.allocator.free(detached.allocation);
    session.deinit(std.testing.allocator);
    shard.read_capacity_bytes = 0;
}

test "read progress and keep-alive idle timeouts are separate" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{ .read_progress_timeout_ns = 1000, .read_idle_timeout_ns = 5000 });
    defer shard.deinit(std.testing.allocator);

    // Session 1: partial frame, fresh -> alive. Session 2: partial frame, stale
    // -> progress timeout closes it. Session 3: empty buffer, stale -> alive
    // (keep-alive idle not reached). Session 4: empty buffer, very stale ->
    // keep-alive idle closes it.
    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = -1, .last_read_ns = 9500 });
    try shard.sessions.put(std.testing.allocator, 2, .{ .fd = -1, .last_read_ns = 8000 });
    try shard.sessions.put(std.testing.allocator, 3, .{ .fd = -1, .last_read_ns = 8000 });
    try shard.sessions.put(std.testing.allocator, 4, .{ .fd = -1, .last_read_ns = 1 });
    for (0..4) |index| {
        try shard.session_directory.append(std.testing.allocator, @intCast(index + 1));
        shard.sessions.getPtr(@intCast(index + 1)).?.directory_index = @intCast(index);
    }
    try shard.sessions.getPtr(1).?.read_buf.appendSlice(std.testing.allocator, "partial");
    try shard.sessions.getPtr(2).?.read_buf.appendSlice(std.testing.allocator, "partial");

    shard.idleScan(std.testing.allocator, 10_000);
    try std.testing.expect(shard.sessions.get(1) != null);
    try std.testing.expect(shard.sessions.get(2) == null);
    try std.testing.expect(shard.sessions.get(3) != null);
    try std.testing.expect(shard.sessions.get(4) == null);
}

test "pipeline redispatch budget defers to the next turn" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{});
    shard.limits.turn_budget.pipeline_redispatch = 1;
    shard.turn.pipeline_redispatch = 1; // budget already consumed this turn
    shard.epoll = try epoll.Epoll.init(linux.EPOLL.CLOEXEC);
    defer shard.deinit(std.testing.allocator);
    // The output heap is preallocated by `setup` in production; tests
    // that bypass setup must honor that contract before enqueueing output.
    try shard.output_heap.preallocate(std.testing.allocator, 64);
    try shard.pending_writes.ensureTotalCapacity(std.testing.allocator, 64);
    try shard.pending_writes_next.ensureTotalCapacity(std.testing.allocator, 64);

    var pair: [2]i32 = undefined;
    const rc = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &pair);
    if (linux.errno(rc) != .SUCCESS) return error.SocketPairFailed;
    defer _ = linux.close(pair[0]);
    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = pair[1] });
    const session = shard.sessions.getPtr(1).?;
    try shard.armReading(session, 1);
    session.keep_alive = true;
    session.stream_ending = true;
    session.state = .writing;
    try session.read_buf.appendSlice(std.testing.allocator, "GET /status HTTP/1.1\r\n\r\n");
    try shard.enqueueOutput(std.testing.allocator, session, 1, .owned(try std.testing.allocator.dupe(u8, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n"), 0));

    shard.flushClientOutput(std.testing.allocator, 1, session);
    // The terminal drain completed but the redispatch was deferred by the
    // per-turn budget; the session is parked for the next turn.
    try std.testing.expect(session.redispatch_queued);
    try std.testing.expectEqual(@as(usize, 1), shard.redispatch_pending.items.len);

    shard.turn = .{};
    shard.drainPendingRedispatches(std.testing.allocator);
    try std.testing.expect(!session.redispatch_queued);
    try std.testing.expectEqual(@as(usize, 0), shard.redispatch_pending.items.len);
    // The pipelined request was dispatched: its frame was consumed from the
    // retained read buffer (the keep-alive session now carries the status
    // response output).
    try std.testing.expectEqual(@as(usize, 0), session.read_buf.items.len);
    try std.testing.expect(session.output_bytes > 0);
}

test "pipeline redispatch deferral re-arms read interest for a split frame" {
    var prep_pool: scheduler.PreparationPool = undefined;
    var registry = virtual_gateway.Registry.init(std.testing.allocator);
    defer registry.deinit();
    var shard = GatewayShard.init(0, &prep_pool, .{
        .jwt_service = try jwt.Service.init("0123456789abcdef0123456789abcdef"),
        .registry = &registry,
    }, .{});
    shard.limits.turn_budget.pipeline_redispatch = 1;
    shard.turn.pipeline_redispatch = 1; // budget already consumed this turn
    shard.epoll = try epoll.Epoll.init(linux.EPOLL.CLOEXEC);
    defer shard.deinit(std.testing.allocator);
    // The output heap is preallocated by `setup` in production; tests
    // that bypass setup must honor that contract before enqueueing output.
    try shard.output_heap.preallocate(std.testing.allocator, 64);
    try shard.pending_writes.ensureTotalCapacity(std.testing.allocator, 64);
    try shard.pending_writes_next.ensureTotalCapacity(std.testing.allocator, 64);

    var pair: [2]i32 = undefined;
    const rc = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &pair);
    if (linux.errno(rc) != .SUCCESS) return error.SocketPairFailed;
    defer _ = linux.close(pair[0]);
    try shard.sessions.put(std.testing.allocator, 1, .{ .fd = pair[1] });
    const session = shard.sessions.getPtr(1).?;
    try shard.armReading(session, 1);
    // Simulate a response write that previously hit EAGAIN: the epoll interest
    // is EPOLLOUT when the terminal drain below completes, and the socket stays
    // writable (the peer never reads), so a stale EPOLLOUT would keep firing.
    session.state = .writing;
    try shard.setInterest(session, 1, .writing);
    session.keep_alive = true;
    session.stream_ending = true;
    // The retained read buffer holds the head of the next pipelined request,
    // split across TCP segments: the terminating CRLF is still in flight.
    try session.read_buf.appendSlice(std.testing.allocator, "GET /status HTTP/1.1\r\n\r");
    try shard.enqueueOutput(std.testing.allocator, session, 1, .owned(try std.testing.allocator.dupe(u8, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n"), 0));

    shard.flushClientOutput(std.testing.allocator, 1, session);
    // The terminal drain completed but the redispatch was deferred; the park
    // must re-arm `.reading`. A wait returns no event while the tail is in
    // flight; the pre-fix stale EPOLLOUT on the always-writable socket would
    // report readiness immediately and keep the shard spinning.
    try std.testing.expect(session.redispatch_queued);
    try std.testing.expectEqual(@as(usize, 1), shard.redispatch_pending.items.len);
    try std.testing.expectEqual(.reading, session.epoll_interest);
    var ready: [2]linux.epoll_event = undefined;
    const ready_count = shard.epoll.wait(&ready, 0) catch unreachable;
    try std.testing.expectEqual(@as(usize, 0), ready_count);

    // The deferred redispatch runs at the top of the next turn; the frame is
    // still incomplete, so it stays pending and read interest stays armed.
    shard.turn = .{};
    shard.drainPendingRedispatches(std.testing.allocator);
    try std.testing.expectEqual(.reading, session.epoll_interest);
    try std.testing.expectEqual(@as(usize, 0), shard.redispatch_pending.items.len);

    // The pipelined tail arrives: with EPOLLIN armed the loop observes it and
    // the drain dispatches the request, consuming the retained frame.
    _ = sys.write(pair[0], "\n") catch unreachable;
    shard.drainClientInput(std.testing.allocator, 1);
    try std.testing.expectEqual(@as(usize, 0), session.read_buf.items.len);
    try std.testing.expect(session.output_bytes > 0);
}
