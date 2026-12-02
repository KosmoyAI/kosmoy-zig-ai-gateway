const std = @import("std");
const linux = std.os.linux;
const sys = @import("kosmoy-gateway-platform").linux;
const types = @import("kosmoy-gateway-platform");
const messages = @import("kosmoy-gateway-upstream").messages;
const upstream = @import("kosmoy-gateway-upstream");
const forwarding = @import("kosmoy-gateway-forwarding");
const forwarding_errors = @import("kosmoy-gateway-forwarding");
const queues = @import("bounded_queues.zig");
const preparation_mod = @import("preparation_scheduler.zig");
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const records = @import("kosmoy-gateway-telemetry");

const max_commands_per_batch = 256;
const max_starts_per_batch = 16;
const max_start_bytes_per_batch = 1024 * 1024;
pub const max_pending_admissions = 1024;
pub const max_pending_admission_bytes = 64 * 1024 * 1024;
const max_preparation_completions = queues.preparation_terminal_capacity;

pub const Job = struct {
    shard_id: types.ShardId,
    session_id: types.SessionId,
    gateway: virtual_gateway.Handle,
    body: forwarding.OwnedBody,
    keep_alive: bool,
    client_protocol: messages.ClientProtocol = .openai_chat,
    // Owned route metadata copied from the request head (MCP routing, or the
    // Anthropic passthrough headers); freed by `submit` on every error path
    // and by the worker on success. Null for OpenAI chat.
    route_meta: ?messages.RouteMeta = null,
};

pub const RequestToken = messages.RequestToken;
pub const RequestContext = messages.RequestContext;

const Start = queues.Start;
const Command = queues.Command;
const Inbox = queues.Inbox;

pub const CompletionResult = queues.CompletionResult;
pub const Completion = queues.Completion;
pub const CompletionQueue = queues.CompletionQueue;
pub const max_lane_pairs = queues.max_lane_pairs;

// Temporary experiment counters for the fused-shard topology. Each counter is
// an atomics-only u64 on its own cache line; increments are guarded by a plain
// `enabled` flag set once before threads start, so a disabled build pays one
// predictable branch.
pub const ShardInstrumentation = struct {
    enabled: bool = false,
    inline_preparations: std.atomic.Value(u64) align(64) = .init(0),
    prep_round_trips: std.atomic.Value(u64) align(64) = .init(0),
    direct_completions: std.atomic.Value(u64) align(64) = .init(0),
    prep_eventfd_writes: std.atomic.Value(u64) align(64) = .init(0),
    prep_eventfd_reads: std.atomic.Value(u64) align(64) = .init(0),
    local_pending_usage: std.atomic.Value(u64) align(64) = .init(0),
    saturation_events: std.atomic.Value(u64) align(64) = .init(0),
    directory_operations: std.atomic.Value(u64) align(64) = .init(0),
    // requests deferred by the per-compiled-target active cap.
    isolation_cap_events: std.atomic.Value(u64) align(64) = .init(0),
    // process-reported aggregate retained read-buffer capacity (bytes),
    // published by every shard as its meter changes. A gauge, not a counter.
    read_capacity_bytes: std.atomic.Value(u64) align(64) = .init(0),

    pub fn count(self: *ShardInstrumentation, comptime name: []const u8) void {
        if (!self.enabled) return;
        _ = @field(self, name).fetchAdd(1, .monotonic);
    }

    pub fn reportReadCapacity(self: *ShardInstrumentation, bytes: usize) void {
        if (!self.enabled) return;
        self.read_capacity_bytes.store(bytes, .release);
    }

    pub fn report(self: *const ShardInstrumentation) void {
        if (!self.enabled) return;
        std.debug.print(
            \\shard instrumentation:
            \\  inline_preparations = {d}
            \\  prep_round_trips = {d}
            \\  direct_completions = {d}
            \\  prep_eventfd_writes = {d}
            \\  prep_eventfd_reads = {d}
            \\  local_pending_usage = {d}
            \\  saturation_events = {d}
            \\  directory_operations = {d}
            \\  isolation_cap_events = {d}
            \\  read_capacity_bytes = {d}
            \\
        , .{
            self.inline_preparations.load(.acquire),
            self.prep_round_trips.load(.acquire),
            self.direct_completions.load(.acquire),
            self.prep_eventfd_writes.load(.acquire),
            self.prep_eventfd_reads.load(.acquire),
            self.local_pending_usage.load(.acquire),
            self.saturation_events.load(.acquire),
            self.directory_operations.load(.acquire),
            self.isolation_cap_events.load(.acquire),
            self.read_capacity_bytes.load(.acquire),
        });
    }
};

// The narrow destination a fused shard publishes to preparation workers. A
// preparation worker never receives a downstream socket or ClientSession pointer;
// it returns owned prepared requests and local responses through the shard's
// bounded prepared lane and completion queue.
pub const ShardHandle = struct {
    event_fd: types.Fd,
    completions: *CompletionQueue,
    prepared_inbox: *queues.PreparedInbox,
    stop_requested: ?*const std.atomic.Value(bool) = null,
};

pub const PreparationWorker = struct {
    inbox: Inbox = .{},
    thread: std.Thread = undefined,
    started: bool = false,
    event_fd: types.Fd = -1,
    pool: *PreparationPool = undefined,
    id: u16 = 0,
    pending_admission: std.ArrayListUnmanaged(queues.PreparedStart) = .empty,
    pending_admission_bytes: usize = 0,
    pending_admission_count: std.atomic.Value(usize) = .init(0),
    pending_completions: std.ArrayListUnmanaged(Completion) = .empty,
    // Cross-thread snapshot of `pending_completions.items.len`, published by
    // this worker and read by the owning shard in `notifyCompletionRetry`.
    // The shard never touches the list itself.
    pending_completion_count: std.atomic.Value(usize) = .init(0),
    admission_retry_requested: std.atomic.Value(bool) = .init(false),
    // capacity wake: set when the last completion push to a shard queue
    // failed (the queue was full) and cleared when one succeeds. While set,
    // the worker sleeps in poll instead of busy-spinning on a full queue.
    // Written by this worker thread (release), read by the owning shard's
    // `notifyCompletionRetry` (acquire) to wake exactly the blocked workers.
    completion_blocked: std.atomic.Value(bool) = .init(false),
};

// The preparation pool: owns the preparation worker threads, the cross-thread
// preparation path, the request directory (cancellation/stale-event identity),
// and the narrow shard destination handles. Upstream transfers run on the
// fused shard threads; this object never owns a client socket or a CURLM.
// Its members are owned by the preparation workers and the shard handles
// published to them.
pub const PreparationPool = struct {
    pub const TerminalReason = enum {
        submit_rollback,
        preparation_failure,
        local_response,
        admission_rejection,
        stale_prepared,
        transport_setup_rejection,
        cancellation,
        worker_disposal,
        shard_teardown,
        terminal_event,
    };
    pub const CancelResult = enum {
        worker_owned,
        shard_owned,
        wrong_shard,
        stale,
    };
    // Every terminal call explicitly reports the concrete payload disposition.
    // Owned variants are destroyed here; `transferred` means a completion was
    // moved to its bounded shard queue, and `already_consumed` means the
    // transport consumed PreparedRequest while rolling back a failed add;
    // `transport_owned` records deferred callback-safe transfer cleanup.
    // This makes the identity transition and its payload outcome one auditable
    // exactly-once contract without teaching RequestDirectory payload types.
    pub const TerminalOwnership = union(enum) {
        none,
        start: Start,
        prepared: queues.PreparedStart,
        completion: Completion,
        transferred,
        already_consumed,
        transport_owned,

        fn consume(self: TerminalOwnership, allocator: std.mem.Allocator) void {
            switch (self) {
                .none, .transferred, .already_consumed, .transport_owned => {},
                .start => |start_value| queues.deinitStart(allocator, start_value),
                .prepared => |prepared_start| prepared_start.prepared.deinit(allocator),
                .completion => |completion| completion.freeOwned(allocator),
            }
        }
    };
    allocator: std.mem.Allocator,
    preparer: forwarding.Preparer,
    preparation_workers: []PreparationWorker = &.{},
    shards: []ShardHandle = &.{},
    directory: preparation_mod.RequestDirectory = undefined,
    // Temporary experiment counters (see ShardInstrumentation).
    instrument: ShardInstrumentation = .{},

    // Explicit scheduler configuration. `max_active_transfers` is the directory
    // capacity input that used to be read from the upstream transport internals;
    // it is supplied by the composition point (`Server.run`) from
    // `upstream.Limits.max_active_transfers`, so the scheduler no longer imports
    // transport implementation files.
    pub const Config = struct {
        preparation_worker_count: usize,
        shard_count: usize,
        // Derived from the upstream facade's documented source so the
        // directory-capacity bound cannot silently diverge from the transport
        // slot arrays (`upstream/engine/transport.zig` keeps the comptime
        // constant that sizes them; `upstream.Limits` is the documented door).
        max_active_transfers: usize = upstream.Limits.max_active_transfers,
    };

    pub fn init(allocator: std.mem.Allocator, config: Config, preparer: forwarding.Preparer) !PreparationPool {
        const preparation_worker_count = config.preparation_worker_count;
        const shard_count = config.shard_count;
        if (preparation_worker_count == 0 or preparation_worker_count > std.math.maxInt(u16)) return error.InvalidWorkerCount;
        const lane_pairs = std.math.mul(usize, preparation_worker_count, shard_count) catch return error.InvalidTopology;
        if (lane_pairs > queues.max_lane_pairs) return error.InvalidTopology;
        // Queued starts on preparation workers, preparation pending admission,
        // shard-local pending admission, and active shard transfers.
        const directory_capacity = preparation_worker_count * (4096 + max_pending_admissions) + shard_count * (max_pending_admissions + config.max_active_transfers);
        var directory = try preparation_mod.RequestDirectory.init(allocator, directory_capacity);
        errdefer directory.deinit();
        const preparation_workers = try allocator.alloc(PreparationWorker, preparation_worker_count);
        errdefer allocator.free(preparation_workers);
        var initialized_preparation: usize = 0;
        errdefer for (preparation_workers[0..initialized_preparation]) |*worker| {
            worker.inbox.deinit(allocator);
            for (worker.pending_admission.items) |pending| pending.prepared.deinit(allocator);
            worker.pending_admission.deinit(allocator);
            for (worker.pending_completions.items) |completion| completion.freeOwned(allocator);
            worker.pending_completions.deinit(allocator);
        };
        for (preparation_workers, 0..) |*worker, index| {
            worker.* = .{ .id = @intCast(index) };
            initialized_preparation += 1;
            // Tests and pre-wiring teardown use no shard destinations but still
            // submit from logical shard zero. Keep one command producer lane;
            // production topology uses the exact shard count.
            try worker.inbox.init(allocator, @max(shard_count, 1));
            try worker.pending_admission.ensureTotalCapacityPrecise(allocator, max_pending_admissions);
            try worker.pending_completions.ensureTotalCapacityPrecise(allocator, max_preparation_completions);
        }
        const shards = try allocator.alloc(ShardHandle, shard_count);
        errdefer allocator.free(shards);
        return .{
            .allocator = allocator,
            .preparer = preparer,
            .preparation_workers = preparation_workers,
            .shards = shards,
            .directory = directory,
        };
    }

    pub fn start(self: *PreparationPool) !void {
        for (self.preparation_workers) |*worker| if (worker.started) return error.AlreadyStarted;
        errdefer self.stopAndJoin();
        for (self.preparation_workers) |*worker| {
            worker.pool = self;
            worker.event_fd = try sys.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
            worker.thread = try std.Thread.spawn(.{}, preparationMain, .{worker});
            worker.started = true;
        }
    }

    // Route a large-body job to a preparation worker. The caller must pass an
    // owned body and gateway handle; both are consumed on every result path.
    // `job.route_meta` (when present) is owned and freed on every error path;
    // on success it moves into the queued Start.
    pub fn submit(self: *PreparationPool, submitted_job: Job) !RequestToken {
        var job = submitted_job;
        var owns_body = true;
        var owns_gateway = true;
        var owns_route_meta = job.route_meta != null;
        // `job.body` remains owned by submit until move into Start; the
        // explicit helper makes the rollback path consume the local owner.
        defer forwarding.freeBody(self.allocator, &job.body, &owns_body);
        defer if (owns_gateway) job.gateway.deinit();
        defer if (owns_route_meta) if (job.route_meta) |meta| meta.deinit(self.allocator);
        const selected = self.selectPreparationWorkers(job.shard_id) orelse return error.SchedulerStopped;
        var worker = selected.primary;
        const alternate = selected.alternate;
        var token = RequestToken{ .request_id = try self.directory.insert(worker.id), .preparer_id = worker.id };
        var context = messages.RequestContext{
            .token = token,
            .shard_id = job.shard_id,
            .session_id = job.session_id,
            .keep_alive = job.keep_alive,
        };
        var start_command = Start{ .context = context, .gateway = job.gateway, .body = job.body, .client_protocol = job.client_protocol, .route_meta = job.route_meta };
        owns_body = false;
        owns_gateway = false;
        owns_route_meta = false;
        errdefer _ = self.terminalizeBeforeTransport(token, .submit_rollback, .{ .start = start_command });
        const needs_wake = worker.inbox.push(job.shard_id, .{ .start = start_command }) catch |err| switch (err) {
            error.InboxFull => blk: {
                const other = alternate orelse return error.UpstreamSaturated;
                if (!self.directory.restampPreparation(token.request_id)) return error.SchedulerStopped;
                worker = other;
                token.preparer_id = worker.id;
                context.token = token;
                start_command.context = context;
                break :blk worker.inbox.push(job.shard_id, .{ .start = start_command }) catch |retry_err| switch (retry_err) {
                    error.InboxFull => return error.UpstreamSaturated,
                    else => return retry_err,
                };
            },
            else => return err,
        };
        self.instrument.count("prep_round_trips");
        self.instrument.count("directory_operations");
        // The destination wake bit coalesces publications. Publish first, then
        // ring: eventfd retains this wake if the worker is between its final
        // empty check and poll, so enqueue-before-sleep cannot be lost.
        if (needs_wake and worker.event_fd >= 0) sys.wake(worker.event_fd);
        return token;
    }

    // Bounded inline preparation on the shard thread (bodies at or below the
    // inline threshold). The shard calls this instead of `submit` so the common
    // path never crosses a thread boundary. `route_meta` (when present) is
    // owned by the caller and consumed by the preparer on every outcome.
    pub fn prepare(self: *PreparationPool, allocator: std.mem.Allocator, gateway: virtual_gateway.Handle, client_protocol: messages.ClientProtocol, route_meta: ?messages.RouteMeta, body: forwarding.OwnedBody, keep_alive: bool) !forwarding.Preparation {
        return self.preparer.prepare(allocator, gateway, client_protocol, route_meta, body, keep_alive);
    }

    pub fn freshRequestId(self: *PreparationPool) !u64 {
        _ = self;
        return messages.makeInlineRequestId(try nextRequestId(&request_id));
    }

    // Convenience for a sole logical shard-zero producer in tests. Concurrent
    // producers must call cancelFromShard.
    pub fn cancel(self: *PreparationPool, token: RequestToken) void {
        _ = self.cancelFromShard(0, token);
    }

    // Cancel a preparation-path request. Transport ownership is validated in
    // the same CAS that publishes the tombstone, so a foreign shard cannot
    // mutate the request while admission races cancellation.
    pub fn cancelFromShard(self: *PreparationPool, shard_id: types.ShardId, token: RequestToken) CancelResult {
        if (token.preparer_id >= self.preparation_workers.len) return .stale;
        const result = self.directory.cancelFromShard(shard_id, token.request_id) orelse return .stale;
        if (result == .wrong_shard) return .wrong_shard;
        self.instrument.count("directory_operations");
        return switch (result) {
            .worker_owned => .worker_owned,
            .transport_owned => .shard_owned,
            .wrong_shard => unreachable,
        };
    }

    pub fn directoryStage(self: *const PreparationPool, token: u64) ?preparation_mod.Stage {
        return self.directory.stage(token);
    }

    // Single pre-transport terminal owner. Every caller declares where the
    // concrete payload went; locally owned body/MCP/prepared/metrics storage is
    // consumed here. Directory removal remains idempotent for stale identities,
    // while Zig value ownership ensures each payload is supplied only once.
    pub fn terminalizeBeforeTransport(self: *PreparationPool, token: RequestToken, reason: TerminalReason, ownership: TerminalOwnership) bool {
        _ = reason;
        // Payload disposal is intentionally independent of directory removal:
        // stale identities still own the concrete value supplied by the caller.
        ownership.consume(self.allocator);
        if (messages.isInlineRequestId(token.request_id)) return false;
        const removed = self.directory.remove(token.request_id);
        if (removed) self.instrument.count("directory_operations");
        return removed;
    }

    // Wake every preparation worker with bounded pending admission so it can
    // retry pushing into a shard prepared lane. A shard calls this after
    // draining its prepared inbox or freeing engine capacity.
    pub fn notifyAdmissionRetry(self: *PreparationPool) void {
        for (self.preparation_workers) |*preparation| {
            if (preparation.pending_admission_count.load(.acquire) != 0) requestAdmissionRetry(preparation);
        }
    }

    // capacity wake: wake exactly the workers whose completion push is
    // blocked on a full shard completion queue. The shard calls this after
    // draining, so each blocked producer rechecks instead of sleeping past
    // available room. Reads are acquire loads paired with the worker's release
    // stores: the count is read first so a visible nonzero count also makes
    // the earlier blocked-flag store visible. A torn observation only skips
    // one wake, which the worker's 1 s poll timeout recovers; the eventfd
    // counter latch makes a spurious wake harmless.
    pub fn notifyCompletionRetry(self: *PreparationPool) void {
        for (self.preparation_workers) |*preparation| {
            if (preparation.pending_completion_count.load(.acquire) != 0 and preparation.completion_blocked.load(.acquire)) {
                if (preparation.event_fd >= 0) sys.wake(preparation.event_fd);
            }
        }
    }

    pub fn stopAndJoin(self: *PreparationPool) void {
        for (self.preparation_workers) |*worker| {
            const needs_wake = worker.inbox.stop();
            if (needs_wake and worker.event_fd >= 0) sys.wake(worker.event_fd);
        }
        for (self.preparation_workers) |*worker| {
            if (worker.started) {
                worker.thread.join();
                worker.started = false;
            }
            if (worker.event_fd >= 0) {
                sys.close(worker.event_fd);
                worker.event_fd = -1;
            }
        }
    }

    pub fn deinit(self: *PreparationPool) void {
        self.stopAndJoin();
        self.instrument.report();
        for (self.preparation_workers) |*worker| {
            self.disposeQueuedStarts(worker);
            worker.inbox.deinit(self.allocator);
            for (worker.pending_admission.items) |pending| pending.prepared.deinit(self.allocator);
            worker.pending_admission.deinit(self.allocator);
            for (worker.pending_completions.items) |completion| completion.freeOwned(self.allocator);
            worker.pending_completions.deinit(self.allocator);
        }
        self.allocator.free(self.preparation_workers);
        self.allocator.free(self.shards);
        self.directory.deinit();
    }

    fn preparationMain(worker: *PreparationWorker) void {
        const self = worker.pool;
        var command_doorbell_ready = true;
        while (true) {
            if (command_doorbell_ready) {
                sys.drainEventFd(worker.event_fd);
                command_doorbell_ready = false;
            }
            self.publishPreparationPending(worker);
            if (worker.admission_retry_requested.swap(false, .acq_rel)) self.retryPendingAdmissions(worker);
            var commands: [max_commands_per_batch]Command = undefined;
            const available_terminals = max_preparation_completions - worker.pending_completions.items.len;
            const count = worker.inbox.drainBatch(&commands, @min(max_starts_per_batch, available_terminals), max_start_bytes_per_batch);
            for (commands[0..count]) |command| switch (command) {
                .start => |start_command| {
                    if (isCancelledStage(self.directory.stage(start_command.context.token.request_id))) {
                        _ = self.terminalizeBeforeTransport(start_command.context.token, .cancellation, .{ .start = start_command });
                    } else self.prepareRequest(worker, start_command);
                },
            };
            if (worker.inbox.drainedAndStopped()) {
                self.disposePreparationWorker(worker);
                return;
            }
            if (worker.inbox.clearWakeAndRescan()) continue;
            if (worker.pending_completions.items.len != 0) {
                // capacity wake: while the shard completion queue was
                // full (the last push failed), this worker cannot make progress
                // and must sleep instead of busy-spinning. The owning shard
                // wakes it after draining (`notifyCompletionRetry`), and the
                // 1 s poll timeout is the backstop for a missed wake.
                if (worker.completion_blocked.load(.acquire)) {
                    var poll_fds = [_]std.posix.pollfd{.{ .fd = worker.event_fd, .events = std.posix.POLL.IN, .revents = 0 }};
                    _ = std.posix.poll(&poll_fds, 1000) catch {};
                    command_doorbell_ready = (poll_fds[0].revents & std.posix.POLL.IN) != 0;
                    continue;
                }
                // A push succeeded or the queue now has capacity: retry on the
                // next iteration without blocking.
                continue;
            }
            var poll_fds = [_]std.posix.pollfd{.{ .fd = worker.event_fd, .events = std.posix.POLL.IN, .revents = 0 }};
            _ = std.posix.poll(&poll_fds, 1000) catch {};
            command_doorbell_ready = (poll_fds[0].revents & std.posix.POLL.IN) != 0;
        }
    }

    fn prepareRequest(self: *PreparationPool, worker: *PreparationWorker, command: Start) void {
        const metrics = self.beginMetrics(command.context.token.request_id, command.gateway, command.body.len(), command.context.keep_alive);
        const preparation = self.preparer.prepare(self.allocator, command.gateway, command.client_protocol, command.route_meta, command.body, command.context.keep_alive) catch |err| {
            command.gateway.deinit();
            if (metrics) |record| record.outcome = .preparation_error;
            self.completePreparation(worker, .{ .context = command.context, .result = .{ .err = err }, .metrics = metrics });
            return;
        };
        command.gateway.deinit();
        switch (preparation) {
            .response => |local| {
                if (metrics) |record| {
                    record.t_prepare_ns = sys.monotonicNs();
                    record.downstream_status = responseStatus(local.body);
                    record.outcome = forwarding_errors.outcomeOfFailure(local.failure.kind);
                    // The failure's attribution must be `.local`: a `.model` /
                    // `.mcp` failure would carry name slices borrowed from a
                    // catalog generation that this stamp site does not retain
                    // (the empty handle below would leave the record without a
                    // retention, dangling the slices before the flusher reads
                    // them). Today every producer uses
                    // `PreparationFailure.of`, which defaults to `.local`; the
                    // assert makes a future non-local failure loud instead of
                    // silent. Carrying the handle alongside a non-local
                    // attribution is a deliberate future change.
                    std.debug.assert(local.failure.attribution == .local);
                    record.setAttribution(local.failure.attribution, .{});
                }
                self.completePreparation(worker, .{ .context = command.context, .result = .{ .response = local.body }, .metrics = metrics });
            },
            .upstream => |prepared_value| {
                var prepared = prepared_value;
                if (metrics) |record| {
                    record.t_prepare_ns = sys.monotonicNs();
                    record.setAttribution(prepared.operation.attribution(), prepared.runtime_handle);
                    record.streaming = prepared.operation.streaming();
                }
                prepared.metrics = metrics;
                self.admitOrPend(worker, .{ .context = command.context, .prepared = prepared });
            },
        }
    }

    // Publish a prepared request into the owning shard's prepared lane. Full
    // lanes fall back to bounded preparation-worker pending admission, matching
    // the original pending-admission bounds and 503 overflow semantics.
    fn admitOrPend(self: *PreparationPool, worker: *PreparationWorker, prepared_start: queues.PreparedStart) void {
        const record = prepared_start;
        self.instrument.count("directory_operations");
        if (self.directory.setStage(record.context.token.request_id, .{ .transport = record.context.shard_id })) {
            if (self.pushToShard(worker, record)) return;
            _ = self.directory.setStage(record.context.token.request_id, .pending_admission);
            return self.pendAdmission(worker, record);
        }
        _ = self.terminalizeBeforeTransport(record.context.token, .stale_prepared, .{ .prepared = record });
    }

    // Best-effort push of one prepared start into the context shard's prepared
    // lane. Consumes the record on every path: on a full lane the record is
    // retained by the preparation worker's pending admission, so this returns
    // false and the caller re-stages it. On a stopped lane or missing shard the
    // record is disposed.
    fn pushToShard(self: *PreparationPool, worker: *PreparationWorker, prepared_start: queues.PreparedStart) bool {
        if (prepared_start.context.shard_id >= self.shards.len) {
            _ = self.terminalizeBeforeTransport(prepared_start.context.token, .admission_rejection, .{ .prepared = prepared_start });
            return true;
        }
        const handle = self.shards[prepared_start.context.shard_id];
        const needs_wake = handle.prepared_inbox.push(worker.id, prepared_start) catch |err| switch (err) {
            error.InboxFull => return false,
            else => {
                _ = self.terminalizeBeforeTransport(prepared_start.context.token, .admission_rejection, .{ .prepared = prepared_start });
                return true;
            },
        };
        if (needs_wake) {
            self.instrument.count("prep_eventfd_writes");
            sys.wake(handle.event_fd);
        }
        return true;
    }

    fn pendAdmission(self: *PreparationPool, worker: *PreparationWorker, prepared_start: queues.PreparedStart) void {
        const bytes = prepared_start.prepared.ownedPayloadBytes();
        if (worker.pending_admission.items.len >= max_pending_admissions or bytes > max_pending_admission_bytes -| worker.pending_admission_bytes) {
            _ = self.terminalizeBeforeTransport(prepared_start.context.token, .admission_rejection, .{ .prepared = prepared_start });
            return self.publishTerminalCompletion(worker, .{ .context = prepared_start.context, .result = .{ .err = error.UpstreamSaturated } });
        }
        worker.pending_admission.appendAssumeCapacity(prepared_start);
        worker.pending_admission_bytes += bytes;
        worker.pending_admission_count.store(worker.pending_admission.items.len, .release);
        requestAdmissionRetry(worker);
    }

    fn retryPendingAdmissions(self: *PreparationPool, worker: *PreparationWorker) void {
        var index: usize = 0;
        var attempts: usize = 0;
        while (index < worker.pending_admission.items.len and attempts < max_starts_per_batch) : (attempts += 1) {
            const prepared_start = worker.pending_admission.items[index];
            if (isCancelledStage(self.directory.stage(prepared_start.context.token.request_id))) {
                worker.pending_admission_bytes -= prepared_start.prepared.ownedPayloadBytes();
                _ = worker.pending_admission.swapRemove(index);
                worker.pending_admission_count.store(worker.pending_admission.items.len, .release);
                _ = self.terminalizeBeforeTransport(prepared_start.context.token, .cancellation, .{ .prepared = prepared_start });
                continue;
            }
            if (!self.directory.setStage(prepared_start.context.token.request_id, .{ .transport = prepared_start.context.shard_id })) {
                index += 1;
                continue;
            }
            if (self.pushToShard(worker, prepared_start)) {
                worker.pending_admission_bytes -= prepared_start.prepared.ownedPayloadBytes();
                _ = worker.pending_admission.swapRemove(index);
                worker.pending_admission_count.store(worker.pending_admission.items.len, .release);
                continue;
            }
            _ = self.directory.setStage(prepared_start.context.token.request_id, .pending_admission);
            index += 1;
        }
    }

    fn completePreparation(self: *PreparationPool, worker: *PreparationWorker, completion: Completion) void {
        const terminal_reason: TerminalReason = switch (completion.result) {
            .response => .local_response,
            .err => .preparation_failure,
        };
        _ = self.terminalizeBeforeTransport(completion.context.token, terminal_reason, .transferred);
        self.publishTerminalCompletion(worker, completion);
    }

    fn publishTerminalCompletion(self: *PreparationPool, worker: *PreparationWorker, completion: Completion) void {
        if (completion.context.shard_id >= self.shards.len) {
            _ = self.terminalizeBeforeTransport(completion.context.token, .admission_rejection, .{ .completion = completion });
            return;
        }
        const handle = self.shards[completion.context.shard_id];
        const needs_wake = handle.completions.push(worker.id, completion) catch {
            // record the full state and sleep (see preparationMain);
            // the owning shard wakes us when it drains capacity. The blocked
            // flag publishes before the retained list so `notifyCompletionRetry`
            // never reads a nonzero count without the flag.
            worker.completion_blocked.store(true, .release);
            std.debug.assert(worker.pending_completions.items.len < worker.pending_completions.capacity);
            worker.pending_completions.appendAssumeCapacity(completion);
            worker.pending_completion_count.store(worker.pending_completions.items.len, .release);
            return;
        };
        worker.completion_blocked.store(false, .release);
        if (needs_wake) {
            self.instrument.count("prep_eventfd_writes");
            sys.wake(handle.event_fd);
        }
    }

    fn publishPreparationPending(self: *PreparationPool, worker: *PreparationWorker) void {
        var index: usize = 0;
        var attempts: usize = 0;
        while (index < worker.pending_completions.items.len and attempts < 64) : (attempts += 1) {
            const completion = worker.pending_completions.items[index];
            const handle = self.shards[completion.context.shard_id];
            const needs_wake = handle.completions.push(worker.id, completion) catch {
                worker.completion_blocked.store(true, .release);
                index += 1;
                continue;
            };
            worker.completion_blocked.store(false, .release);
            _ = worker.pending_completions.swapRemove(index);
            worker.pending_completion_count.store(worker.pending_completions.items.len, .release);
            if (needs_wake) {
                self.instrument.count("prep_eventfd_writes");
                sys.wake(handle.event_fd);
            }
        }
    }

    fn disposePreparationWorker(self: *PreparationPool, worker: *PreparationWorker) void {
        for (worker.pending_admission.items) |pending| {
            _ = self.terminalizeBeforeTransport(pending.context.token, .worker_disposal, .{ .prepared = pending });
        }
        worker.pending_admission.clearRetainingCapacity();
        worker.pending_admission_bytes = 0;
        worker.pending_admission_count.store(0, .release);
        for (worker.pending_completions.items) |completion| {
            _ = self.terminalizeBeforeTransport(completion.context.token, .worker_disposal, .{ .completion = completion });
        }
        worker.pending_completions.clearRetainingCapacity();
        worker.pending_completion_count.store(0, .release);
    }

    const WorkerSelection = struct { primary: *PreparationWorker, alternate: ?*PreparationWorker };

    fn selectPreparationWorkers(self: *PreparationPool, shard_id: types.ShardId) ?WorkerSelection {
        if (self.preparation_workers.len == 0) return null;
        const affine_index = shard_id % self.preparation_workers.len;
        if (self.preparation_workers.len == 1) return .{ .primary = &self.preparation_workers[affine_index], .alternate = null };
        var mixed: usize = shard_id;
        mixed ^= mixed >> 16;
        mixed *%= 0x7feb352d;
        mixed ^= mixed >> 15;
        var other_index = mixed % self.preparation_workers.len;
        if (other_index == affine_index) other_index = (other_index + 1) % self.preparation_workers.len;
        const affine = &self.preparation_workers[affine_index];
        const other = &self.preparation_workers[other_index];
        const affine_bytes = affine.inbox.queuedStartBytes();
        const other_bytes = other.inbox.queuedStartBytes();
        const choose_other = other_bytes < affine_bytes or (other_bytes == affine_bytes and other.inbox.depth() < affine.inbox.depth());
        return if (choose_other) .{ .primary = other, .alternate = affine } else .{ .primary = affine, .alternate = other };
    }

    // Create and stamp the preparation half of a telemetry record. Best-effort:
    // allocation failure returns null and the request proceeds unrecorded.
    fn beginMetrics(self: *PreparationPool, metrics_request_id: u64, gateway: virtual_gateway.Handle, body_len: usize, keep_alive: bool) ?*records.RequestMetrics {
        const record = records.RequestMetrics.create(self.allocator, metrics_request_id, gateway.gateway.id) catch return null;
        record.keep_alive = keep_alive;
        record.t_dequeue_ns = sys.monotonicNs();
        record.request_body_bytes = body_len;
        record.requested_at_ms = records.requestedAtMs();
        return record;
    }

    fn disposeQueuedStarts(self: *PreparationPool, worker: *PreparationWorker) void {
        var commands: [max_commands_per_batch]Command = undefined;
        while (true) {
            const count = worker.inbox.drainBatch(&commands, max_starts_per_batch, max_start_bytes_per_batch);
            if (count == 0) return;
            for (commands[0..count]) |command| switch (command) {
                .start => |queued_start| {
                    _ = self.terminalizeBeforeTransport(queued_start.context.token, .worker_disposal, .{ .start = queued_start });
                },
            };
        }
    }
};

fn requestAdmissionRetry(worker: *PreparationWorker) void {
    if (!worker.admission_retry_requested.swap(true, .acq_rel) and worker.event_fd >= 0) sys.wake(worker.event_fd);
}

fn isCancelledStage(stage: ?preparation_mod.Stage) bool {
    const value = stage orelse return false;
    return switch (value) {
        .cancelled => true,
        else => false,
    };
}

// Read the downstream status from a locally encoded response such as the
// preparation 400/404. Returns 0 when the bytes are not a framed HTTP response.
pub fn responseStatus(bytes: []const u8) u16 {
    if (!std.mem.startsWith(u8, bytes, "HTTP/")) return 0;
    const after_space = std.mem.indexOfScalar(u8, bytes, ' ') orelse return 0;
    const status_start = after_space + 1;
    if (bytes.len - status_start < 3) return 0;
    return std.fmt.parseUnsigned(u16, bytes[status_start .. status_start + 3], 10) catch 0;
}

var request_id: std.atomic.Value(u64) = .init(1);

fn nextRequestId(counter: *std.atomic.Value(u64)) !u64 {
    var current = counter.load(.monotonic);
    while (current <= messages.max_request_origin_payload) {
        const next = if (current == messages.max_request_origin_payload) messages.request_origin_bit else current + 1;
        if (counter.cmpxchgWeak(current, next, .monotonic, .monotonic)) |observed| {
            current = observed;
        } else return current;
    }
    return error.RequestIdExhausted;
}

test "preparation selection retains affine worker on equal load" {
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 2, .shard_count = 1 }, .{ .prepareFn = undefined });
    defer pool.deinit();
    try std.testing.expectEqual(@as(u16, 1), pool.selectPreparationWorkers(1).?.primary.id);
}

test "preparation selection prefers queued bytes then depth" {
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 2, .shard_count = 1 }, .{ .prepareFn = undefined });
    defer pool.deinit();

    const selection = pool.selectPreparationWorkers(0).?;
    const affine = &pool.preparation_workers[0];
    const other = selection.alternate.?;
    try std.testing.expectEqual(affine.id, selection.primary.id);

    affine.inbox.start_bytes.value.store(2, .release);
    other.inbox.start_bytes.value.store(1, .release);
    try std.testing.expectEqual(other.id, pool.selectPreparationWorkers(0).?.primary.id);

    affine.inbox.start_bytes.value.store(1, .release);
    other.inbox.start_bytes.value.store(1, .release);
    affine.inbox.commands.value.store(2, .release);
    other.inbox.commands.value.store(1, .release);
    try std.testing.expectEqual(other.id, pool.selectPreparationWorkers(0).?.primary.id);
}

test "preparation selection has one candidate for one worker" {
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 1 }, .{ .prepareFn = undefined });
    defer pool.deinit();
    const selection = pool.selectPreparationWorkers(0).?;
    try std.testing.expectEqual(@as(u16, 0), selection.primary.id);
    try std.testing.expect(selection.alternate == null);
}

test "alternate admission preserves request id and payload" {
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 2, .shard_count = 1 }, .{ .prepareFn = undefined });
    defer pool.deinit();
    const primary = pool.selectPreparationWorkers(0).?.primary;
    const context = messages.RequestContext{ .token = .{ .request_id = 1, .preparer_id = primary.id }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    for (0..queues.command_lane_capacity) |_| {
        _ = try primary.inbox.push(0, .{ .start = .{
            .context = context,
            .gateway = .{ .gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "full", "Full") },
            .body = .fromAllocation(try std.testing.allocator.alloc(u8, 0)),
        } });
    }
    const token = try pool.submit(.{
        .shard_id = 0,
        .session_id = 7,
        .gateway = .{ .gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "alternate", "Alternate") },
        .body = .fromAllocation(try std.testing.allocator.dupe(u8, "payload")),
        .keep_alive = false,
    });
    try std.testing.expectEqual(@as(usize, 1), pool.directory.count());
    try std.testing.expectEqual(pool.selectPreparationWorkers(0).?.alternate.?.id, token.preparer_id);
    var batch: [max_commands_per_batch]Command = undefined;
    const count = pool.preparation_workers[token.preparer_id].inbox.drainBatch(&batch, 1, max_start_bytes_per_batch);
    try std.testing.expectEqual(@as(usize, 1), count);
    const start = batch[0].start;
    try std.testing.expectEqual(token.request_id, start.context.token.request_id);
    try std.testing.expectEqualStrings("payload", start.body.bytes);
    _ = pool.terminalizeBeforeTransport(token, .worker_disposal, .{ .start = start });
}

test "skewed spillover returns to origin and preserves lifecycle disposal" {
    const TestPreparer = struct {
        fn prepare(allocator: std.mem.Allocator, gateway: virtual_gateway.Handle, client_protocol: messages.ClientProtocol, route_meta: ?messages.RouteMeta, body: forwarding.OwnedBody, keep_alive: bool) !forwarding.Preparation {
            _ = gateway;
            _ = client_protocol;
            _ = keep_alive;
            if (route_meta) |meta| meta.deinit(allocator);
            body.deinit(allocator);
            return .{ .response = .{
                .body = try allocator.dupe(u8, "HTTP/1.1 503 Service Unavailable\r\n\r\n"),
                .failure = forwarding.PreparationFailure.of(.saturated),
            } };
        }
    };
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 2, .shard_count = 2 }, .{ .prepareFn = TestPreparer.prepare });
    var pool_live = true;
    defer if (pool_live) pool.deinit();
    var prepared_inboxes: [2]queues.PreparedInbox = .{ .{}, .{} };
    for (&prepared_inboxes) |*inbox| try inbox.init(std.testing.allocator, 2);
    defer for (&prepared_inboxes) |*inbox| inbox.deinit(std.testing.allocator);
    var completions: [2]CompletionQueue = .{ .{}, .{} };
    for (&completions) |*queue| try queue.init(std.testing.allocator, 2);
    defer for (&completions) |*queue| queue.deinit(std.testing.allocator);
    for (0..2) |shard_id| pool.shards[shard_id] = .{ .event_fd = -1, .completions = &completions[shard_id], .prepared_inbox = &prepared_inboxes[shard_id] };
    for (pool.preparation_workers) |*worker| worker.pool = &pool;

    const affine = &pool.preparation_workers[0];
    affine.inbox.start_bytes.value.store(32 * 1024, .release);
    const token = try pool.submit(.{
        .shard_id = 0,
        .session_id = 41,
        .gateway = .{ .gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "spill", "Spill") },
        .body = .fromAllocation(try std.testing.allocator.alloc(u8, 9 * 1024)),
        .keep_alive = false,
    });
    try std.testing.expectEqual(@as(u16, 1), token.preparer_id);
    var commands: [1]Command = undefined;
    try std.testing.expectEqual(@as(usize, 1), pool.preparation_workers[1].inbox.drainBatch(&commands, 1, max_start_bytes_per_batch));
    pool.prepareRequest(&pool.preparation_workers[1], commands[0].start);
    const completion = completions[0].pop().?;
    try std.testing.expectEqual(@as(types.ShardId, 0), completion.context.shard_id);
    try std.testing.expectEqual(@as(types.SessionId, 41), completion.context.session_id);
    try std.testing.expectEqual(token, completion.context.token);
    try std.testing.expect(completions[1].pop() == null);
    switch (completion.result) {
        .response => |response| try std.testing.expectEqual(@as(u16, 503), responseStatus(response)),
        else => return error.TestExpectedResponse,
    }
    var owned_completion = completion;
    owned_completion.freeOwned(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), pool.directory.count());

    const cancelled_token = try pool.submit(.{
        .shard_id = 0,
        .session_id = 42,
        .gateway = .{ .gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "cancel", "Cancel") },
        .body = .fromAllocation(try std.testing.allocator.alloc(u8, 9 * 1024)),
        .keep_alive = false,
    });
    try std.testing.expectEqual(PreparationPool.CancelResult.worker_owned, pool.cancelFromShard(0, cancelled_token));
    try std.testing.expectEqual(@as(usize, 1), pool.preparation_workers[1].inbox.drainBatch(&commands, 1, max_start_bytes_per_batch));
    const cancelled = commands[0].start;
    try std.testing.expect(isCancelledStage(pool.directory.stage(cancelled_token.request_id)));
    try std.testing.expect(pool.terminalizeBeforeTransport(cancelled_token, .cancellation, .{ .start = cancelled }));

    const stale_token = RequestToken{ .request_id = try pool.directory.insert(1), .preparer_id = 1 };
    try std.testing.expect(pool.terminalizeBeforeTransport(stale_token, .terminal_event, .none));
    pool.admitOrPend(&pool.preparation_workers[1], .{
        .context = .{ .token = stale_token, .shard_id = 0, .session_id = 43, .keep_alive = false },
        .prepared = .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "stale")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/v1", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = false } } },
    });
    try std.testing.expect(prepared_inboxes[0].pop() == null);

    _ = try pool.submit(.{
        .shard_id = 0,
        .session_id = 44,
        .gateway = .{ .gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "shutdown", "Shutdown") },
        .body = .fromAllocation(try std.testing.allocator.alloc(u8, 9 * 1024)),
        .keep_alive = false,
    });
    pool.deinit();
    pool_live = false;
}

test "preparation pool rejects lane matrix beyond topology bound" {
    try std.testing.expectError(error.InvalidTopology, PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 17, .shard_count = 16 }, .{ .prepareFn = undefined }));
}

test "preparation pool partial initialization cleans every allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var pool = try PreparationPool.init(allocator, .{ .preparation_worker_count = 3, .shard_count = 2 }, .{ .prepareFn = undefined });
            pool.deinit();
        }
    }.run, .{});
}

test "preparation pool teardown and rejection free route metadata" {
    const TestMeta = struct {
        fn alloc() !messages.RouteMeta {
            return .{ .mcp = try messages.McpRouteMeta.init(std.testing.allocator, "tools-server", .{ .accept = "application/json", .content_type = "application/json", .session_id = "client-session-1" }) };
        }
        fn allocAnthropic() !messages.RouteMeta {
            return .{ .anthropic = try messages.AnthropicHeaders.init(std.testing.allocator, "2023-06-01", "tools-2024-04-04") };
        }
    };
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 0 }, .{ .prepareFn = undefined });
    defer pool.deinit();
    // Teardown frees the queued start's meta (submitted to a stopped worker).
    _ = try pool.submit(.{
        .shard_id = 0,
        .session_id = 1,
        .gateway = .{ .gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "gateway", "Gateway") },
        .body = .fromAllocation(try std.testing.allocator.dupe(u8, "queued")),
        .keep_alive = false,
        .route_meta = try TestMeta.alloc(),
    });

    _ = try pool.submit(.{
        .shard_id = 0,
        .session_id = 2,
        .gateway = .{ .gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "gateway", "Gateway") },
        .body = .fromAllocation(try std.testing.allocator.dupe(u8, "queued")),
        .keep_alive = false,
        .client_protocol = .anthropic_messages,
        .route_meta = try TestMeta.allocAnthropic(),
    });

    // Saturation rejection frees the rejected start's meta on the error path.
    // The two submitted starts already occupy lane slots, so fill the
    // remaining `command_lane_capacity - 2`.
    const context = messages.RequestContext{ .token = .{ .request_id = 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    for (0..queues.command_lane_capacity - 2) |_| {
        _ = try pool.preparation_workers[0].inbox.push(0, .{ .start = .{
            .context = context,
            .gateway = .{ .gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "queued", "Queued") },
            .body = .fromAllocation(try std.testing.allocator.alloc(u8, 0)),
        } });
    }
    const gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "gateway", "Gateway");
    try std.testing.expectError(error.UpstreamSaturated, pool.submit(.{
        .shard_id = 0,
        .session_id = 1,
        .gateway = .{ .gateway = gateway },
        .body = .fromAllocation(try std.testing.allocator.alloc(u8, 0)),
        .keep_alive = false,
        .route_meta = try TestMeta.alloc(),
    }));
}

test "inbox start byte budget counts route metadata" {
    var inbox: queues.Inbox = .{};
    try inbox.init(std.testing.allocator, 1);
    defer inbox.deinit(std.testing.allocator);
    const gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "gateway", "Gateway");
    const meta: messages.RouteMeta = .{ .mcp = try messages.McpRouteMeta.init(std.testing.allocator, "tools-server", .{ .accept = "application/json", .content_type = "application/json", .session_id = "client-session-1" }) };
    const body = try std.testing.allocator.alloc(u8, 8);
    const context = messages.RequestContext{ .token = .{ .request_id = 7, .preparer_id = 0 }, .shard_id = 0, .session_id = 7, .keep_alive = false };
    _ = try inbox.push(0, .{ .start = .{
        .context = context,
        .gateway = .{ .gateway = gateway },
        .body = .fromAllocation(body),
        .route_meta = meta,
    } });
    try std.testing.expectEqual(body.len + meta.ownedBytes(), inbox.queuedStartBytes());
    var batch: [1]queues.Command = undefined;
    const count = inbox.drainBatch(&batch, 1, std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 0), inbox.queuedStartBytes());
    const start = batch[0].start;
    start.gateway.deinit();
    start.body.deinit(std.testing.allocator);
    start.route_meta.?.deinit(std.testing.allocator);
}

test "worker blocks on a full completion queue and publishes after capacity frees" {
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 1 }, .{ .prepareFn = undefined });
    defer pool.deinit();
    var prepared_inbox: queues.PreparedInbox = .{};
    try prepared_inbox.init(std.testing.allocator, 1);
    defer prepared_inbox.deinit(std.testing.allocator);
    var completions: CompletionQueue = .{};
    try completions.init(std.testing.allocator, 1);
    defer completions.deinit(std.testing.allocator);
    pool.shards[0] = .{ .event_fd = -1, .completions = &completions, .prepared_inbox = &prepared_inbox };
    const worker = &pool.preparation_workers[0];
    worker.pool = &pool;

    // Fill the shard completion lane (one lane, one worker).
    for (0..queues.completion_lane_capacity) |index| {
        _ = try completions.push(0, .{ .context = .{ .token = .{ .request_id = index + 1, .preparer_id = 0 }, .shard_id = 0, .session_id = index + 1, .keep_alive = false }, .result = .{ .err = error.TestCompletion } });
    }
    try std.testing.expect(!worker.completion_blocked.load(.acquire));
    const blocked = Completion{ .context = .{ .token = .{ .request_id = 9001, .preparer_id = 0 }, .shard_id = 0, .session_id = 9001, .keep_alive = false }, .result = .{ .err = error.TestCompletion } };
    pool.publishTerminalCompletion(worker, blocked);
    // The full queue is recorded as a blocked state (the worker will sleep in
    // preparationMain instead of busy-spinning), and the completion is retained.
    try std.testing.expect(worker.completion_blocked.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), worker.pending_completions.items.len);
    try std.testing.expectEqual(@as(usize, 1), worker.pending_completion_count.load(.acquire));

    // Free one slot: the retry publishes the pending completion and clears the
    // blocked flag.
    var drained = completions.pop().?;
    drained.freeOwned(std.testing.allocator);
    pool.publishPreparationPending(worker);
    try std.testing.expect(!worker.completion_blocked.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), worker.pending_completions.items.len);
    try std.testing.expectEqual(@as(usize, 0), worker.pending_completion_count.load(.acquire));
    // The retained completion reached the shard queue.
    const published = completions.pop().?;
    published.freeOwned(std.testing.allocator);
}

test "completion capacity wake rings exactly the blocked workers" {
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 2, .shard_count = 1 }, .{ .prepareFn = undefined });
    defer pool.deinit();
    var prepared_inbox: queues.PreparedInbox = .{};
    try prepared_inbox.init(std.testing.allocator, 1);
    defer prepared_inbox.deinit(std.testing.allocator);
    var completions: CompletionQueue = .{};
    try completions.init(std.testing.allocator, 2);
    defer completions.deinit(std.testing.allocator);
    pool.shards[0] = .{ .event_fd = -1, .completions = &completions, .prepared_inbox = &prepared_inbox };
    // One worker is blocked on the full queue; the other has no pending
    // completions. Only the blocked worker's doorbell may ring.
    const blocked = &pool.preparation_workers[0];
    blocked.pool = &pool;
    blocked.event_fd = try sys.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    defer sys.close(blocked.event_fd);
    const idle = &pool.preparation_workers[1];
    idle.pool = &pool;
    idle.event_fd = try sys.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    defer sys.close(idle.event_fd);
    for (0..queues.completion_lane_capacity) |index| {
        _ = try completions.push(0, .{ .context = .{ .token = .{ .request_id = index + 1, .preparer_id = 0 }, .shard_id = 0, .session_id = index + 1, .keep_alive = false }, .result = .{ .err = error.TestCompletion } });
    }
    pool.publishTerminalCompletion(blocked, .{ .context = .{ .token = .{ .request_id = 9001, .preparer_id = 0 }, .shard_id = 0, .session_id = 9001, .keep_alive = false }, .result = .{ .err = error.TestCompletion } });
    try std.testing.expect(blocked.completion_blocked.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), blocked.pending_completion_count.load(.acquire));

    pool.notifyCompletionRetry();
    var blocked_counter: u64 = 0;
    _ = sys.read(blocked.event_fd, std.mem.asBytes(&blocked_counter)) catch unreachable;
    try std.testing.expectEqual(@as(u64, 1), blocked_counter);
    var idle_counter: u64 = 0;
    _ = sys.read(idle.event_fd, std.mem.asBytes(&idle_counter)) catch unreachable;
    try std.testing.expectEqual(@as(u64, 0), idle_counter);
}

test "preparation pool saturation rejects without completion queue recursion" {
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 1 }, .{ .prepareFn = undefined });
    defer pool.deinit();
    const directory_baseline = pool.directory.count();
    const context = messages.RequestContext{ .token = .{ .request_id = 1, .preparer_id = 0 }, .shard_id = 0, .session_id = 1, .keep_alive = false };
    for (0..queues.command_lane_capacity) |_| {
        _ = try pool.preparation_workers[0].inbox.push(0, .{ .start = .{
            .context = context,
            .gateway = .{ .gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "queued", "Queued") },
            .body = .fromAllocation(try std.testing.allocator.alloc(u8, 0)),
        } });
    }
    const gateway = try virtual_gateway.VirtualGateway.create(std.testing.allocator, "gateway", "Gateway");
    try std.testing.expectError(error.UpstreamSaturated, pool.submit(.{
        .shard_id = 0,
        .session_id = 1,
        .gateway = .{ .gateway = gateway },
        .body = .fromAllocation(try std.testing.allocator.alloc(u8, 0)),
        .keep_alive = false,
    }));
    try std.testing.expectEqual(directory_baseline, pool.directory.count());
}

test "directory cancellation validates shard ownership and stale tokens" {
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 2 }, .{ .prepareFn = undefined });
    defer pool.deinit();
    const token = try pool.directory.insert(0);
    // Stage .preparation (queued on the prep worker): the directory tombstone
    // reports no shard-local cleanup.
    try std.testing.expectEqual(PreparationPool.CancelResult.worker_owned, pool.cancelFromShard(0, .{ .request_id = token, .preparer_id = 0 }));
    // Reinsert and move to .transport (handed to the shard): cancellation
    // from a foreign shard does not mutate it, while its owner gets cleanup.
    const token2 = try pool.directory.insert(0);
    try std.testing.expect(pool.directory.setStage(token2, .{ .transport = 0 }));
    try std.testing.expectEqual(PreparationPool.CancelResult.wrong_shard, pool.cancelFromShard(1, .{ .request_id = token2, .preparer_id = 0 }));
    try std.testing.expectEqual(preparation_mod.Stage{ .transport = 0 }, pool.directory.stage(token2).?);
    try std.testing.expectEqual(PreparationPool.CancelResult.shard_owned, pool.cancelFromShard(0, .{ .request_id = token2, .preparer_id = 0 }));
    try std.testing.expectEqual(preparation_mod.Stage.cancelled, pool.directory.stage(token).?);
    try std.testing.expectEqual(preparation_mod.Stage.cancelled, pool.directory.stage(token2).?);
    try std.testing.expect(pool.terminalizeBeforeTransport(.{ .request_id = token, .preparer_id = 0 }, .cancellation, .none));
    try std.testing.expect(pool.terminalizeBeforeTransport(.{ .request_id = token2, .preparer_id = 0 }, .cancellation, .none));
    try std.testing.expectEqual(PreparationPool.CancelResult.stale, pool.cancelFromShard(0, .{ .request_id = token2, .preparer_id = 0 }));
}

test "admission and cancellation race preserves one atomic owner" {
    const Race = struct {
        directory: *preparation_mod.RequestDirectory,
        token: u64,
        admitted: std.atomic.Value(bool) = .init(false),

        fn admit(self: *@This()) void {
            self.admitted.store(self.directory.setStage(self.token, .{ .transport = 0 }), .release);
        }
    };

    for (0..1000) |_| {
        var directory = try preparation_mod.RequestDirectory.init(std.testing.allocator, 1);
        defer directory.deinit();
        const token = try directory.insert(0);
        var race = Race{ .directory = &directory, .token = token };
        const thread = try std.Thread.spawn(.{}, Race.admit, .{&race});
        const cancelled = directory.cancelFromShard(1, token).?;
        thread.join();

        if (race.admitted.load(.acquire)) {
            try std.testing.expectEqual(preparation_mod.CancelResult.wrong_shard, cancelled);
            try std.testing.expectEqual(preparation_mod.Stage{ .transport = 0 }, directory.stage(token).?);
        } else {
            try std.testing.expectEqual(preparation_mod.CancelResult.worker_owned, cancelled);
            try std.testing.expectEqual(preparation_mod.Stage.cancelled, directory.stage(token).?);
        }
    }
}

test "inline request counter exhausts without crossing into directory identity" {
    var counter: std.atomic.Value(u64) = .init(messages.max_request_origin_payload);
    const last = try nextRequestId(&counter);
    try std.testing.expectEqual(messages.max_request_origin_payload, last);
    try std.testing.expectError(error.RequestIdExhausted, nextRequestId(&counter));
    try std.testing.expect(messages.isInlineRequestId(try messages.makeInlineRequestId(last)));
}

test "inline and directory request identities cannot collide" {
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 1 }, .{ .prepareFn = undefined });
    defer pool.deinit();
    const directory_id = try pool.directory.insert(0);
    const inline_id = try pool.freshRequestId();
    try std.testing.expect(!messages.isInlineRequestId(directory_id));
    try std.testing.expect(messages.isInlineRequestId(inline_id));
    try std.testing.expect(directory_id != inline_id);
    _ = pool.terminalizeBeforeTransport(.{ .request_id = directory_id, .preparer_id = 0 }, .worker_disposal, .none);
}

test "pre transport failure matrix consumes every owned payload exactly once" {
    const Matrix = struct {
        fn token(pool: *PreparationPool, reason: PreparationPool.TerminalReason) !RequestToken {
            const request_id_value = try pool.directory.insert(0);
            if (reason == .admission_rejection or reason == .stale_prepared or reason == .transport_setup_rejection or reason == .shard_teardown or reason == .terminal_event) {
                try std.testing.expect(pool.directory.setStage(request_id_value, .{ .transport = 0 }));
            } else if (reason == .cancellation) {
                _ = pool.directory.cancelFromShard(0, request_id_value);
            } else if (reason == .worker_disposal) {
                try std.testing.expect(pool.directory.setStage(request_id_value, .pending_admission));
            }
            return .{ .request_id = request_id_value, .preparer_id = 0 };
        }

        fn run(allocator: std.mem.Allocator, reason: PreparationPool.TerminalReason) !void {
            var pool = try PreparationPool.init(allocator, .{ .preparation_worker_count = 1, .shard_count = 1 }, .{ .prepareFn = undefined });
            defer pool.deinit();
            const baseline = pool.directory.count();
            defer std.debug.assert(pool.directory.count() == baseline);

            const start_token = try token(&pool, reason);
            var start_live = true;
            errdefer if (start_live) {
                _ = pool.terminalizeBeforeTransport(start_token, reason, .none);
            };
            const gateway = try virtual_gateway.VirtualGateway.create(allocator, "terminal-start", "Terminal Start");
            var owns_gateway = true;
            errdefer if (owns_gateway) gateway.deinit();
            const body = try allocator.dupe(u8, "owned body");
            var owns_body = true;
            errdefer if (owns_body) allocator.free(body);
            const mcp = try messages.McpRouteMeta.init(allocator, "server", .{ .accept = "application/json", .content_type = "application/json", .session_id = "session" });
            _ = pool.terminalizeBeforeTransport(start_token, reason, .{ .start = .{
                .context = .{ .token = start_token, .shard_id = 0, .session_id = 1, .keep_alive = false },
                .gateway = .{ .gateway = gateway },
                .body = .fromAllocation(body),
                .route_meta = .{ .mcp = mcp },
            } });
            owns_gateway = false;
            owns_body = false;
            start_live = false;
            try std.testing.expectEqual(baseline, pool.directory.count());

            const prepared_token = try token(&pool, reason);
            var prepared_live = true;
            errdefer if (prepared_live) {
                _ = pool.terminalizeBeforeTransport(prepared_token, reason, .none);
            };
            const prepared_body = try allocator.dupe(u8, "prepared body");
            var owns_prepared_body = true;
            errdefer if (owns_prepared_body) allocator.free(prepared_body);
            const prepared_metrics = try records.RequestMetrics.create(allocator, prepared_token.request_id, "terminal-prepared");
            _ = pool.terminalizeBeforeTransport(prepared_token, reason, .{ .prepared = .{
                .context = .{ .token = prepared_token, .shard_id = 0, .session_id = 2, .keep_alive = false },
                .prepared = .{ .body = .fromAllocation(prepared_body), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/v1", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = false } }, .metrics = prepared_metrics },
            } });
            owns_prepared_body = false;
            prepared_live = false;
            try std.testing.expectEqual(baseline, pool.directory.count());

            const completion_token = try token(&pool, reason);
            var completion_live = true;
            errdefer if (completion_live) {
                _ = pool.terminalizeBeforeTransport(completion_token, reason, .none);
            };
            const response = try allocator.dupe(u8, "HTTP/1.1 503 Service Unavailable\r\n\r\n");
            var owns_response = true;
            errdefer if (owns_response) allocator.free(response);
            const completion_metrics = try records.RequestMetrics.create(allocator, completion_token.request_id, "terminal-completion");
            _ = pool.terminalizeBeforeTransport(completion_token, reason, .{ .completion = .{
                .context = .{ .token = completion_token, .shard_id = 0, .session_id = 3, .keep_alive = false },
                .result = .{ .response = response },
                .metrics = completion_metrics,
            } });
            owns_response = false;
            completion_live = false;
            try std.testing.expectEqual(baseline, pool.directory.count());
            try std.testing.expect(!pool.terminalizeBeforeTransport(completion_token, reason, .none));
        }
    };

    inline for (std.meta.tags(PreparationPool.TerminalReason)) |reason| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, Matrix.run, .{reason});
    }
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 1 }, .{ .prepareFn = undefined });
    defer pool.deinit();
    const inline_token = RequestToken{ .request_id = try messages.makeInlineRequestId(1), .preparer_id = 0 };
    try std.testing.expect(!pool.terminalizeBeforeTransport(inline_token, .terminal_event, .none));
}

test "preparation admission publishes into the context shard prepared lane" {
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 2 }, .{ .prepareFn = undefined });
    defer pool.deinit();
    var prepared_inboxes: [2]queues.PreparedInbox = .{ .{}, .{} };
    for (&prepared_inboxes) |*inbox| try inbox.init(std.testing.allocator, 1);
    defer for (&prepared_inboxes) |*inbox| inbox.deinit(std.testing.allocator);
    var completions: [2]CompletionQueue = .{ .{}, .{} };
    for (&completions) |*queue| try queue.init(std.testing.allocator, 1);
    defer for (&completions) |*queue| queue.deinit(std.testing.allocator);
    pool.shards[0] = .{ .event_fd = -1, .completions = &completions[0], .prepared_inbox = &prepared_inboxes[0] };
    pool.shards[1] = .{ .event_fd = -1, .completions = &completions[1], .prepared_inbox = &prepared_inboxes[1] };

    const worker = &pool.preparation_workers[0];
    worker.pool = &pool;
    const token = try pool.directory.insert(0);
    const context = messages.RequestContext{ .token = .{ .request_id = token, .preparer_id = 0 }, .shard_id = 1, .session_id = 7, .keep_alive = false };
    pool.admitOrPend(worker, .{
        .context = context,
        .prepared = .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "prepared")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/v1", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = false } } },
    });
    // The prepared start landed in shard 1's prepared lane, not shard 0's.
    var delivered = prepared_inboxes[1].pop().?;
    delivered.prepared.deinit(std.testing.allocator);
    try std.testing.expect(prepared_inboxes[0].pop() == null);
    // The directory entry stays until the shard reaches terminal completion.
    try std.testing.expectEqual(@as(usize, 1), pool.directory.count());
}

test "preparation pending admission retries into the shard lane" {
    var pool = try PreparationPool.init(std.testing.allocator, .{ .preparation_worker_count = 1, .shard_count = 1 }, .{ .prepareFn = undefined });
    defer pool.deinit();
    var prepared_inbox: queues.PreparedInbox = .{};
    try prepared_inbox.init(std.testing.allocator, 1);
    defer prepared_inbox.deinit(std.testing.allocator);
    var completions: CompletionQueue = .{};
    try completions.init(std.testing.allocator, 1);
    defer completions.deinit(std.testing.allocator);
    pool.shards[0] = .{ .event_fd = -1, .completions = &completions, .prepared_inbox = &prepared_inbox };

    const worker = &pool.preparation_workers[0];
    worker.pool = &pool;
    const pending_token = try pool.directory.insert(0);
    const pending_owner = messages.RequestContext{ .token = .{ .request_id = pending_token, .preparer_id = 0 }, .shard_id = 0, .session_id = 9, .keep_alive = false };
    // Fill the shard lane so admission falls back to pending admission.
    for (0..queues.prepared_lane_capacity) |_| {
        _ = try prepared_inbox.push(0, .{
            .context = pending_owner,
            .prepared = .{ .body = .fromAllocation(try std.testing.allocator.alloc(u8, 0)), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/v1", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = false } } },
        });
    }
    pool.admitOrPend(worker, .{
        .context = pending_owner,
        .prepared = .{ .body = .fromAllocation(try std.testing.allocator.dupe(u8, "pending")), .client_protocol = .openai_chat, .upstream_protocol = .openai_chat, .operation = .{ .model = .{ .target = .{ .url = "http://127.0.0.1/v1", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "", .provider_account_id = "" }, .cache_key = .{ .generation_id = 1 }, .streaming = false } } },
    });
    try std.testing.expectEqual(@as(usize, 1), worker.pending_admission.items.len);
    // Draining the lane frees capacity; the retry publishes the pending start.
    var drained = prepared_inbox.pop().?;
    drained.prepared.deinit(std.testing.allocator);
    pool.retryPendingAdmissions(worker);
    try std.testing.expectEqual(@as(usize, 0), worker.pending_admission.items.len);
    var published = prepared_inbox.pop().?;
    published.prepared.deinit(std.testing.allocator);
    // The directory entry stays until the shard reaches terminal completion.
    try std.testing.expectEqual(preparation_mod.Stage{ .transport = 0 }, pool.directory.stage(pending_token).?);
}
