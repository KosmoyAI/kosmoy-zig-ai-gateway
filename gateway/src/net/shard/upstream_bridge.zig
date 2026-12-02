const std = @import("std");
const linux = std.os.linux;
const sys = @import("kosmoy-gateway-platform").linux;
const client_session = @import("../client_session.zig");
const messages = @import("kosmoy-gateway-upstream").messages;
const upstream_client = @import("kosmoy-gateway-upstream");
const scheduler = @import("kosmoy-gateway-scheduler");
const queues = @import("kosmoy-gateway-scheduler");
const records = @import("kosmoy-gateway-telemetry");
const transport_mod = @import("kosmoy-gateway-upstream");
const admission = @import("admission.zig");
const metrics = @import("metrics.zig");
const write_path = @import("write_path.zig");
const shard_mod = @import("../shard.zig");
const GatewayShard = shard_mod.GatewayShard;

// The bridge between preparation workers / the upstream transport and the
// shard's downstream output. Completions and transport events are identity
// gated, then funneled into `write_path`. All functions run on the owning
// shard thread.

pub fn drainPreparationResults(shard: *GatewayShard, allocator: std.mem.Allocator) bool {
    // Completions are produced by preparation worker threads, but consumed only here by
    // the owning shard.  If the client disappeared while work was running,
    // the session lookup fails and the response memory is freed.
    var completions: [shard_mod.completion_batch_capacity]scheduler.Completion = undefined;
    var source_workers: [shard_mod.completion_batch_capacity]u16 = undefined;
    var processed: usize = 0;
    var bytes: usize = 0;
    while (processed < shard.limits.turn_budget.completion_records and bytes < shard.limits.turn_budget.completion_bytes) {
        const count = shard.completions.drainBatch(&completions, &source_workers, shard.limits.turn_budget.completion_bytes - bytes);
        if (count == 0) break;
        for (completions[0..count]) |completion| bytes += queues.completionOwnedBytes(completion);
        for (completions[0..count]) |completion| deliverPreparationCompletion(shard, allocator, completion);
        processed += count;
    }
    if (shard.completions.clearWakeAndRescan()) sys.wake(shard.event_fd);
    // capacity wake: draining released completion capacity, so wake the
    // workers blocked on a full queue.
    if (processed > 0) shard.preparation_pool.notifyCompletionRetry();
    return processed > 0;
}

pub fn deliverPreparationCompletion(shard: *GatewayShard, allocator: std.mem.Allocator, completion: scheduler.Completion) void {
    const context = completion.context;
    if (context.shard_id != shard.id) {
        completion.freeOwned(allocator);
        return;
    }

    const session = shard.sessions.getPtr(context.session_id) orelse {
        completion.freeOwned(allocator);
        return;
    };

    // Every completion, including a local preparation response, is tied
    // to the exact preparation-worker token. A delayed event from another
    // preparation worker must not become valid merely because request ids match.
    if (!session.matchesToken(context.token)) {
        completion.freeOwned(allocator);
        return;
    }

    // The worker stamps the transfer's upstream protocol onto the context
    // before any event is emitted; carry it into the stamps so the stream-usage
    // parser dispatches without any provider state.
    session.metrics_stamps.upstream_protocol = context.upstream_protocol;

    switch (completion.result) {
        .response => |response| {
            session.token = null;
            session.metrics_stamps.t_head_ns = sys.monotonicNs();
            metrics.acceptMetrics(session, completion.metrics);
            write_path.commitTerminal(shard, allocator, session, context.session_id, .owned(response, 0), context.keep_alive);
        },
        .err => |err| {
            if (err == error.UpstreamSaturated) {
                // One row per request: drop the worker's preparation record
                // and let `recordLocalFailure` submit the synthetic
                // `.saturated` row (with the 503 status). Accepting both
                // would double-count the request in the metrics table.
                if (completion.metrics) |record| record.destroy();
                session.token = null;
                metrics.recordLocalFailure(shard, allocator, session, .saturated, 503);
                const unavailable = write_path.errorBody(session.client_protocol, .unavailable, allocator, context.keep_alive) catch {
                    write_path.closeSession(shard, allocator, context.session_id);
                    return;
                };
                write_path.commitTerminal(shard, allocator, session, context.session_id, .owned(unavailable, 0), context.keep_alive);
                return;
            }
            metrics.acceptMetrics(session, completion.metrics);
            write_path.closeSession(shard, allocator, context.session_id);
        },
    }
}

pub fn onUpstreamEvent(shard: *GatewayShard, allocator: std.mem.Allocator, context: messages.RequestContext, event: messages.EventData, m_metrics: ?*records.RequestMetrics) void {
    const session_id = context.session_id;
    const session = shard.sessions.getPtr(session_id) orelse {
        messages.deinitEvent(event, allocator);
        if (m_metrics) |record| record.destroy();
        return;
    };

    switch (event) {
        .buffered => |buffered| {
            session.metrics_stamps.t_head_ns = sys.monotonicNs();
            if (m_metrics) |record| {
                record.outcome = .ok;
                record.downstream_status = buffered.status;
                metrics.acceptMetrics(session, m_metrics);
            }
            const head = upstream_client.buildBufferedHead(allocator, buffered, context.keep_alive) catch {
                allocator.free(buffered.body);
                write_path.closeSession(shard, allocator, session_id);
                return;
            };
            // The completion's body moves directly into shard output. Only
            // the small HTTP head is new; no full response concatenation is
            // allocated. enqueueOwned frees both buffers on failure.
            write_path.commitTerminal(shard, allocator, session, session_id, .buffered(head, buffered.body), context.keep_alive);
        },
        .response_head => |head| {
            if (session.response_head_committed) {
                // Defensive: a duplicate streaming head is dropped. Its
                // session id (if any) is a borrow of the slot capture buffer,
                // not owned by the event, so there is nothing to free.
                return;
            }
            // The transfer retains the record until a terminal event; a head
            // alone must never submit or destroy it.
            session.metrics_stamps.t_head_ns = sys.monotonicNs();
            sys.setSockOptInt(session.fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, 1) catch {
                write_path.closeSession(shard, allocator, session_id);
                return;
            };
            const bytes = upstream_client.buildStreamingHead(allocator, head, context.keep_alive) catch {
                write_path.closeSession(shard, allocator, session_id);
                return;
            };
            session.response_head_committed = true;
            session.upstream_chunked = head.chunked;
            write_path.enqueueOutput(shard, allocator, session, session_id, .owned(bytes, 0)) catch {
                write_path.closeSession(shard, allocator, session_id);
                return;
            };
            session.keep_alive = context.keep_alive;
            write_path.queueOutputFlush(shard, allocator, session, session_id);
        },
        .data => |data| {
            if (!session.response_head_committed) {
                allocator.free(data);
                write_path.closeSession(shard, allocator, session_id);
                return;
            }
            // data is already an owned completion allocation. Keep it as the
            // middle scatter/gather slice instead of copying it merely to add
            // HTTP chunk syntax around it; the size prefix is formatted into
            // the output chunk's inline buffer. enqueueOutput frees the body
            // on failure.
            write_path.enqueueOutput(shard, allocator, session, session_id, .framed(data.len, data)) catch {
                write_path.closeSession(shard, allocator, session_id);
                return;
            };
            write_path.queueOutputFlush(shard, allocator, session, session_id);
        },
        .end => {
            if (!session.response_head_committed) {
                // The completion record is no longer owned by the transport
                // event once this terminal path is reached.  Accept it first
                // so close/failure cleanup submits that same row instead of
                // synthesizing a second disconnected record while stamps are
                // still active.
                if (m_metrics) |record| {
                    record.outcome = .upstream_failure;
                    record.downstream_status = record.upstream_status;
                    metrics.acceptMetrics(session, record);
                }
                write_path.failBeforeHead(shard, allocator, session_id, context.keep_alive);
                return;
            }
            if (m_metrics) |record| {
                record.outcome = .ok;
                record.downstream_status = record.upstream_status;
                if (session.metrics_stamps.stream_usage_present) record.usage = session.metrics_stamps.stream_usage;
                // The gateway publishes usage without prices; the backend
                // snapshots pricing and computes cost when persisting the event.
                metrics.acceptMetrics(session, m_metrics);
            }
            const final_chunk: ?client_session.OutputChunk = if (session.upstream_chunked) blk: {
                const final = upstream_client.finalChunk(allocator) catch {
                    write_path.closeSession(shard, allocator, session_id);
                    return;
                };
                break :blk .owned(final, 0);
            } else null;
            write_path.commitTerminal(shard, allocator, session, session_id, final_chunk, null);
        },
        .failure => |reason| {
            if (m_metrics) |record| {
                // An absolute-deadline timeout is recorded as the typed
                // `upstream_timeout` outcome; every other failure stays
                // `upstream_failure`.
                record.outcome = if (reason == .timeout) .upstream_timeout else .upstream_failure;
                record.downstream_status = record.upstream_status;
                metrics.acceptMetrics(session, m_metrics);
            }
            if (session.upstreamFailureAction() == .send_gateway_error) {
                // An absolute-deadline timeout before the head is a 504 semantic
                // failure; every other pre-head failure stays 502. POST
                // is never retried either way.
                if (reason == .timeout) return write_path.failDeadline(shard, allocator, session_id, context.keep_alive);
                return write_path.failBeforeHead(shard, allocator, session_id, context.keep_alive);
            }
            session.keep_alive = false;
            session.stream_ending = true;
            if (session.currentOutput() == null) {
                write_path.closeSession(shard, allocator, session_id);
            } else {
                write_path.queueOutputFlush(shard, allocator, session, session_id);
            }
        },
    }
}

// Transport event sink: curl events are delivered directly on this shard
// thread. Identity-gated exactly like a completion: the event must belong
// to the session's current token, and terminal events release the
// preparation-path directory entry.
pub fn onTransportEvent(shard: *GatewayShard, context: messages.RequestContext, event: messages.EventData, m_metrics: ?*records.RequestMetrics) void {
    const allocator = shard.allocator;
    const terminal = switch (event) {
        .buffered, .end, .failure => true,
        .response_head, .data => false,
    };
    const session = shard.sessions.getPtr(context.session_id) orelse {
        messages.deinitEvent(event, allocator);
        if (m_metrics) |record| record.destroy();
        if (terminal) admission.releaseTerminalIdentity(shard, context);
        return;
    };
    if (!session.matchesToken(context.token)) {
        messages.deinitEvent(event, allocator);
        if (m_metrics) |record| record.destroy();
        if (terminal) admission.releaseTerminalIdentity(shard, context);
        return;
    }
    session.metrics_stamps.upstream_protocol = context.upstream_protocol;
    shard.preparation_pool.instrument.count("direct_completions");
    if (terminal) admission.releaseTerminalIdentity(shard, context);
    onUpstreamEvent(shard, allocator, context, event, m_metrics);
}

// UpstreamTransport event sink for a fused shard. The context is the owning
// GatewayShard; every event is handled inline on the same thread, so the transport
// never observes a cross-thread queue or a full delivery path.
pub fn emitOnShard(sink_context: *anyopaque, context: messages.RequestContext, event: messages.EventData, m_metrics: ?*records.RequestMetrics) !void {
    const shard: *GatewayShard = @ptrCast(@alignCast(sink_context));
    onTransportEvent(shard, context, event, m_metrics);
}
