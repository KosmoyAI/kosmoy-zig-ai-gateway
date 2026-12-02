const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("kosmoy-gateway-platform").linux;
const types = @import("kosmoy-gateway-platform");
const client_session = @import("../client_session.zig");
const endpoints = @import("kosmoy-gateway-api").router;
const http = @import("kosmoy-gateway-http");
const messages = @import("kosmoy-gateway-upstream").messages;
const records = @import("kosmoy-gateway-telemetry");
const forwarding = @import("kosmoy-gateway-forwarding");
const scheduler = @import("kosmoy-gateway-scheduler");
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const admission = @import("admission.zig");
const metrics = @import("metrics.zig");
const write_path = @import("write_path.zig");
const auth = @import("kosmoy-gateway-security");
const shard_mod = @import("../shard.zig");
const GatewayShard = shard_mod.GatewayShard;

// Downstream read path: accept, client input drain, HTTP dispatch and the
// fused inline fast path. All functions operate on `*GatewayShard` and run on
// the owning shard thread.

pub fn acceptConnections(shard: *GatewayShard, allocator: std.mem.Allocator) !void {
    // Drain accepts until EAGAIN: level-triggered epoll reports that the
    // listener may have work, not how many sessions are queued. EINTR is
    // retried because no state changed; transient errors on a pending client
    // yield to the next epoll cycle. Descriptor or kernel-memory exhaustion is
    // a process-wide shortage, not a listener failure: the shard pauses
    // accepting until the next maintenance tick (`pauseAccepting`) so the
    // still-readable listener neither stops the process nor spins a CPU, and
    // pending clients wait in the kernel backlog. Any other accept error means
    // a broken listener and escapes. The per-turn accept budget bounds one
    // turn's accepts; the still-readable listener re-fires the next epoll turn.
    var accepted: usize = 0;
    while (accepted < shard.limits.turn_budget.accept) {
        const fd = sys.accept4(shard.listen_fd, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK) catch |err| switch (err) {
            error.Again, error.Retry => return,
            error.Interrupted => continue,
            error.DescriptorExhausted, error.ResourceExhausted => {
                pauseAccepting(shard, err);
                return;
            },
            else => return err,
        };
        accepted += 1;

        // ClientSession admission: once a shard is at its client ceiling,
        // further accepted fds are closed immediately. This bounds the
        // session table, epoll registrations, and pending-write work.
        if (shard.sessions.count() >= shard.limits.max_clients_per_shard) {
            sys.close(fd);
            continue;
        }

        const session_id = shard.next_session_id;
        shard.next_session_id += 1;

        // put() copies the ClientSession value into the unmanaged hash map.  The
        // fd is closed immediately if allocation fails, otherwise the shard
        // becomes the sole owner of that fd.
        shard.sessions.put(allocator, session_id, .{ .fd = fd }) catch |err| {
            sys.close(fd);
            return err;
        };

        const session = shard.sessions.getPtr(session_id).?;
        session.last_read_ns = sys.monotonicNs();
        // The session directory drives the cursor-based maintenance scan
        //; preallocated, so this append cannot fail in production.
        const directory_index: u32 = @intCast(shard.session_directory.items.len);
        shard.session_directory.append(allocator, session_id) catch {
            write_path.closeSession(shard, allocator, session_id);
            return error.OutOfMemory;
        };
        session.directory_index = directory_index;
        // A failed registration (ENOMEM, or ENOSPC at the epoll watch limit)
        // can persist across clients: drop this client and back off admission
        // while continuing to serve the existing sessions.
        armReading(shard, session, session_id) catch |err| {
            write_path.closeSession(shard, allocator, session_id);
            pauseAccepting(shard, err);
            return;
        };
    }
}

// Stop listener readiness until the next maintenance tick. A level-triggered
// listener whose accept fails with EMFILE/ENFILE (or ENOBUFS/ENOMEM) stays
// readable, so without the pause every turn would retry it. The interest MOD
// cannot fail for a registered descriptor; if it ever did, the listener just
// stays armed.
pub fn pauseAccepting(shard: *GatewayShard, reason: anyerror) void {
    if (shard.accept_paused) return;
    shard.epoll.mod(shard.listen_fd, shard_mod.LISTEN_TOKEN, 0) catch return;
    shard.accept_paused = true;
    _ = shard.accept_pauses.fetchAdd(1, .monotonic);
    std.debug.print("shard {} paused accepting until the next maintenance tick: {s}\n", .{ shard.id, @errorName(reason) });
}

// Re-arm a paused listener. A failed MOD leaves it paused until the next tick.
pub fn resumeAccepting(shard: *GatewayShard) void {
    if (!shard.accept_paused) return;
    shard.epoll.mod(shard.listen_fd, shard_mod.LISTEN_TOKEN, linux.EPOLL.IN) catch return;
    shard.accept_paused = false;
}

pub fn drainClientInput(shard: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId) void {
    const session = shard.sessions.getPtr(session_id) orelse return;
    if (session.state != .reading) return;

    // The scratch buffer is temporary stack memory.  Bytes that form the HTTP
    // stream are appended into session.read_buf because requests can be split
    // across several TCP packets.
    var buf: [16 * 1024]u8 = undefined;
    var read_any = false;
    var bytes_read: usize = 0;
    var final_dispatch_pending = false;
    while (true) {
        const read_len = sys.read(session.fd, &buf) catch |err| switch (err) {
            error.Again => break,
            error.Interrupted => continue,
            else => {
                write_path.closeSession(shard, allocator, session_id);
                return;
            },
        };

        if (read_len == 0) {
            write_path.closeSession(shard, allocator, session_id);
            return;
        }

        read_any = true;
        bytes_read += read_len;
        if (session.read_buf.items.len + read_len > http.max_request_bytes) {
            write_path.closeSession(shard, allocator, session_id);
            return;
        }
        // Retained read-capacity meter: reserve the growth before
        // appending, charging `read_buf.capacity`. Precise reservation keeps
        // the actual capacity equal to the charged amount.
        const required_capacity = session.read_buf.items.len + read_len;
        if (required_capacity > session.read_buf.capacity) {
            const growth = required_capacity - session.read_buf.capacity;
            if (growth > shard.limits.max_read_capacity_bytes_per_shard -| shard.read_capacity_bytes) {
                write_path.closeSession(shard, allocator, session_id);
                return;
            }
            const previous_capacity = session.read_buf.capacity;
            session.read_buf.ensureTotalCapacityPrecise(allocator, required_capacity) catch {
                write_path.closeSession(shard, allocator, session_id);
                return;
            };
            shard.read_capacity_bytes += session.read_buf.capacity - previous_capacity;
            shard.preparation_pool.instrument.reportReadCapacity(shard.read_capacity_bytes);
        }
        session.read_buf.appendSliceAssumeCapacity(buf[0..read_len]);
        if (session.authenticated_gateway == null) switch (beginRequest(shard, allocator, session_id)) {
            .pending => final_dispatch_pending = true,
            .handled, .closed => return,
        };
        // A short read usually means the socket is drained; the read budget
        // also yields so one fast sender cannot monopolize the batch. Level
        // triggering reports any remaining bytes as a later event.
        if (read_len < buf.len or bytes_read >= shard.limits.read_budget_bytes) break;
    }

    if (!read_any) return;
    session.last_read_ns = sys.monotonicNs();
    shard.turn.read_bytes += bytes_read;

    // The in-loop dispatch already scanned the buffer after the final append
    // and found the frame incomplete; the buffer is unchanged since, so the
    // trailing rescan would only repeat that parse.
    if (session.authenticated_gateway != null or !final_dispatch_pending)
        _ = beginRequest(shard, allocator, session_id);
}

pub fn writeReady(shard: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId) void {
    const session = shard.sessions.getPtr(session_id) orelse return;
    if (session.state != .writing) return;
    flushClientOutput(shard, allocator, session_id, session);
}

// Drain queued output for one session and apply the terminal/intermediate
// transitions. Called from both the EPOLLOUT path (`writeReady`) and the
// end-of-batch eager flush (`flushPendingOutputs`). On EAGAIN it arms
// EPOLLOUT; in the epoll path the interest cache suppresses that MOD.
pub fn flushClientOutput(shard: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, session: *client_session.ClientSession) void {
    var credit_to_return: client_session.ReleasedCredit = .{};
    var vectors: [16]std.posix.iovec_const = undefined;
    while (session.currentOutput() != null) {
        const vector_count = session.outputVectors(&vectors);
        std.debug.assert(vector_count > 0);
        const written = sys.writev(session.fd, vectors[0..vector_count]) catch |err| switch (err) {
            error.Again => {
                if (!write_path.releaseStreamCredit(shard, allocator, session_id, session, credit_to_return)) return;
                // A write-armed socket already stays armed; the cache makes
                // this MOD a no-op there. The eager flush needs the arm.
                setInterest(shard, session, session_id, .writing) catch write_path.closeSession(shard, allocator, session_id);
                return;
            },
            error.Interrupted => continue,
            else => {
                write_path.closeSession(shard, allocator, session_id);
                return;
            },
        };
        if (written == 0) break;
        session.write_progress_ns = sys.monotonicNs();
        shard.turn.write_bytes += written;
        const bytes_before = session.output_bytes;
        const records_before = credit_to_return.records;
        credit_to_return.add(session.consumeOutput(allocator, written));
        shard.turn.write_records += credit_to_return.records - records_before;
        shard.output_bytes -|= bytes_before - session.output_bytes;
    }
    // A writable callback can release several framed streaming chunks. One
    // credit command carries both bytes and chunk count: bytes reopen the
    // window, while count releases the matching in-flight records. EAGAIN
    // flushes this aggregate so a paused upstream resumes promptly.
    if (!write_path.releaseStreamCredit(shard, allocator, session_id, session, credit_to_return)) return;
    // Keep the output-budget eviction heap in sync with released bytes.
    shard.output_heap.upsert(session_id, session.output_bytes);

    if (session.currentOutput() != null) return;
    if (!session.stream_ending) {
        session.state = .queued;
        setInterest(shard, session, session_id, .paused) catch write_path.closeSession(shard, allocator, session_id);
        return;
    }
    // Only a terminal drain finalizes telemetry; intermediate streaming
    // drains must leave the per-request stamps (and streaming usage) intact.
    metrics.finalizeMetrics(shard, session);
    if (!session.keep_alive) {
        write_path.closeSession(shard, allocator, session_id);
        return;
    }

    // Retain read and output queue capacity across keep-alive requests.
    session.state = .reading;
    session.token = null;
    session.response_head_committed = false;
    session.upstream_chunked = false;
    session.stream_ending = false;

    // Pipelined-redispatch per-turn budget: the crossing request is
    // included; the next one is deferred to the next turn via the shard's
    // redispatch list plus a self-wake, because no socket event will re-fire
    // for bytes already sitting in the retained read buffer.
    if (shard.turn.pipeline_redispatch >= shard.limits.turn_budget.pipeline_redispatch) {
        if (!session.redispatch_queued) {
            session.redispatch_queued = true;
            shard.redispatch_pending.append(allocator, session_id) catch {
                write_path.closeSession(shard, allocator, session_id);
                return;
            };
        }
        // Re-arm read interest exactly like the non-deferred path below. This
        // park may be reached with EPOLLOUT still armed (a response write that
        // hit EAGAIN earlier in this drain). Leaving that interest in place on
        // a now-writable socket would busy-spin the shard on the level-triggered
        // EPOLLOUT and, because EPOLLIN is not armed, stall any pipelined tail
        // bytes still in flight until the read-progress timeout closes the
        // connection (liveness). `setInterest` is cached, so a session
        // already on `.reading` pays nothing.
        setInterest(shard, session, session_id, .reading) catch write_path.closeSession(shard, allocator, session_id);
        sys.wake(shard.event_fd);
        return;
    }
    shard.turn.pipeline_redispatch += 1;

    if (beginRequest(shard, allocator, session_id) != .pending) return;

    const reading_session = shard.sessions.getPtr(session_id) orelse return;
    if (reading_session.state == .reading) setInterest(shard, reading_session, session_id, .reading) catch {
        write_path.closeSession(shard, allocator, session_id);
    };
}

// Distinguish incomplete input from terminal handling and close. Callers may
// continue using their session pointer only after `.pending`.
pub fn beginRequest(shard: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId) shard_mod.DispatchResult {
    const session = shard.sessions.getPtr(session_id) orelse return .closed;
    if (session.state != .reading) return .handled;

    const maybe_parsed = http.parse(session.read_buf.items) catch {
        write_path.closeSession(shard, allocator, session_id);
        return .closed;
    };
    const parsed = maybe_parsed orelse return authenticateCompleteHead(shard, allocator, session_id, session);
    const request = parsed.request;

    const matched_route = endpoints.route(request);
    switch (matched_route) {
        .local => |handler| {
            const response = handler(allocator, request, parsed.keep_alive) catch {
                write_path.closeSession(shard, allocator, session_id);
                return .closed;
            };
            session.consumeFrame(parsed.frame_len);
            write_path.commitTerminal(shard, allocator, session, session_id, .owned(response, 0), parsed.keep_alive);
            return .handled;
        },
        .forwarded_chat => session.client_protocol = .openai_chat,
        .forwarded_messages => session.client_protocol = .anthropic_messages,
        .forwarded_mcp => session.client_protocol = .mcp_jsonrpc,
    }

    const gateway = if (session.authenticated_gateway) |authenticated| blk: {
        session.authenticated_gateway = null;
        break :blk authenticated;
    } else blk: {
        const authenticated = shard.authenticator.authenticate(allocator, request, credentialHeaders(session.client_protocol)) catch {
            const unauthorized = write_path.unauthorized(session.client_protocol, allocator, parsed.keep_alive) catch {
                write_path.closeSession(shard, allocator, session_id);
                return .closed;
            };
            session.consumeFrame(parsed.frame_len);
            write_path.commitTerminal(shard, allocator, session, session_id, .owned(unauthorized, 0), parsed.keep_alive);
            return .handled;
        };
        // First authentication on this session: keep the credential id
        // for every keep-alive/pipelined request that follows. A prior
        // credential exists only if an earlier request authenticated
        // without going through the head-auth path; free it before
        // replacing.
        if (session.authenticated_credential_id.len > 0) allocator.free(session.authenticated_credential_id);
        session.authenticated_credential_id = authenticated.credential_id;
        break :blk authenticated.handle;
    };

    session.metrics_stamps.active = true;
    session.metrics_stamps.t_frame_ns = sys.monotonicNs();
    session.metrics_stamps.requested_at_ms = records.requestedAtMs();
    // Per-request state must not leak across keep-alive reuse.
    session.metrics_stamps.stream_usage_present = false;
    // The transfer context stamp overrides this after the identity gate;
    // this initial value covers gateway-local failures.
    session.metrics_stamps.upstream_protocol = messages.upstreamProtocolOfClient(session.client_protocol);
    const copy_len = @min(gateway.gateway.id.len, session.metrics_stamps.gateway_id.len);
    @memcpy(session.metrics_stamps.gateway_id[0..copy_len], gateway.gateway.id[0..copy_len]);
    session.metrics_stamps.gateway_id_len = copy_len;
    const cred_len = @min(session.authenticated_credential_id.len, session.metrics_stamps.credential_id.len);
    @memcpy(session.metrics_stamps.credential_id[0..cred_len], session.authenticated_credential_id[0..cred_len]);
    session.metrics_stamps.credential_id_len = cred_len;

    if (std.mem.eql(u8, request.version, "HTTP/1.0")) {
        gateway.deinit();
        metrics.recordLocalFailure(shard, allocator, session, .version_not_supported, 505);
        const response = write_path.errorBody(session.client_protocol, .http_version, allocator, false) catch {
            write_path.closeSession(shard, allocator, session_id);
            return .closed;
        };
        session.consumeFrame(parsed.frame_len);
        write_path.commitTerminal(shard, allocator, session, session_id, .owned(response, 0), false);
        return .handled;
    }

    // Owned route metadata (MCP routing, or the Anthropic passthrough headers)
    // copied from the request head on this shard thread. Handed to the
    // preparer (inline or worker path), which consumes it on every outcome;
    // the safety net frees it on the paths that return before the handoff.
    var route_meta: ?messages.RouteMeta = null;
    defer if (route_meta) |meta| meta.deinit(allocator);
    route_meta = endpoints.collectRouteMeta(allocator, session.client_protocol, request) catch |err| switch (err) {
        error.InvalidRouteHeader => {
            gateway.deinit();
            metrics.recordLocalFailure(shard, allocator, session, .invalid_request, 400);
            const response = write_path.errorBody(session.client_protocol, .invalid_header, allocator, parsed.keep_alive) catch {
                write_path.closeSession(shard, allocator, session_id);
                return .closed;
            };
            session.consumeFrame(parsed.frame_len);
            write_path.commitTerminal(shard, allocator, session, session_id, .owned(response, 0), parsed.keep_alive);
            return .handled;
        },
        else => {
            gateway.deinit();
            write_path.closeSession(shard, allocator, session_id);
            return .closed;
        },
    };

    // Only the parsed body crosses the thread boundary. Copy small bodies before
    // compacting read_buf: request.body is a view into shard-owned storage,
    // while bytes after frame_len may already be the next pipelined request.
    // `owned_body` is the sole owner after this duplicate. `moveBody` below
    // clears it before handing the allocation to inline preparation or the
    // bounded worker queue; every pre-transfer failure frees this variable.
    var owned_body: forwarding.OwnedBody = undefined;
    if (request.body.len <= shard.limits.inline_prepare_threshold_bytes) {
        owned_body = .fromAllocation(allocator.dupe(u8, request.body) catch {
            gateway.deinit();
            write_path.closeSession(shard, allocator, session_id);
            return .closed;
        });
        session.consumeFrame(parsed.frame_len);
    } else {
        const body_offset = parsed.frame_len - request.body.len;
        const suffix_len = session.read_buf.items.len - parsed.frame_len;
        const old_capacity = session.read_buf.capacity;
        if (suffix_len > shard.limits.max_read_capacity_bytes_per_shard -| (shard.read_capacity_bytes - old_capacity)) {
            gateway.deinit();
            write_path.closeSession(shard, allocator, session_id);
            return .closed;
        }
        const retained: []u8 = if (suffix_len > 0) allocator.alloc(u8, suffix_len) catch {
            gateway.deinit();
            write_path.closeSession(shard, allocator, session_id);
            return .closed;
        } else @constCast(&.{});
        const detached = session.extractFrameBody(parsed.frame_len, body_offset, retained);
        shard.read_capacity_bytes = shard.read_capacity_bytes - old_capacity + session.read_buf.capacity;
        shard.preparation_pool.instrument.reportReadCapacity(shard.read_capacity_bytes);
        owned_body = .{ .allocation = detached.allocation, .bytes = detached.bytes };
    }
    const request_body_len = owned_body.len();
    session.keep_alive = parsed.keep_alive;
    session.state = .queued;

    // While queued, epoll interest is `.paused`: only EPOLLRDHUP stays
    // registered, so a remote close is still noticed but no input is read.
    // This enforces backpressure: one in-flight request per session, and no
    // preparation worker touching socket fds.
    setInterest(shard, session, session_id, .paused) catch {
        gateway.deinit();
        var body_owned = true;
        forwarding.freeBody(allocator, &owned_body, &body_owned);
        write_path.closeSession(shard, allocator, session_id);
        return .closed;
    };

    // Submit-time stamps precede the inline path: a local response commits on
    // this thread, so the merge must already see the submission time.
    session.metrics_stamps.t_submit_ns = sys.monotonicNs();
    session.metrics_stamps.request_body_bytes = request_body_len;

    // Hybrid fast path: small bounded bodies prepare inline on this shard
    // thread and are admitted directly to the shard's own transport, skipping
    // every thread boundary. Large bodies keep the preparation-worker route
    // so unbounded JSON/alias work cannot stall shard socket progress.
    if (owned_body.len() <= shard.limits.inline_prepare_threshold_bytes) {
        const body = forwarding.moveBody(&owned_body);
        const result = prepareAndStartUpstream(shard, allocator, session_id, session, gateway, body, parsed.keep_alive, route_meta);
        // The preparer consumed the meta on every outcome.
        route_meta = null;
        return result;
    }

    const token = shard.preparation_pool.submit(.{
        .shard_id = shard.id,
        .session_id = session_id,
        .gateway = gateway,
        .body = forwarding.moveBody(&owned_body),
        .keep_alive = parsed.keep_alive,
        .client_protocol = session.client_protocol,
        .route_meta = route_meta,
    }) catch |err| switch (err) {
        error.UpstreamSaturated => {
            // `submit` consumed (freed) the meta on this error path.
            route_meta = null;
            metrics.recordLocalFailure(shard, allocator, session, .saturated, 503);
            const unavailable = write_path.errorBody(session.client_protocol, .unavailable, allocator, parsed.keep_alive) catch {
                write_path.closeSession(shard, allocator, session_id);
                return .closed;
            };
            write_path.commitTerminal(shard, allocator, session, session_id, .owned(unavailable, 0), parsed.keep_alive);
            return .handled;
        },
        else => {
            // `submit` consumed (freed) the meta on this error path.
            route_meta = null;
            write_path.closeSession(shard, allocator, session_id);
            return .closed;
        },
    };
    route_meta = null;
    session.response_head_committed = false;
    session.stream_ending = false;
    session.token = token;

    return .handled;
}

// The Anthropic messages route also accepts the gateway key in `x-api-key`,
// the header the official Anthropic SDKs send; every other forwarded route
// takes `Authorization: Bearer` only.
fn credentialHeaders(client_protocol: messages.ClientProtocol) auth.CredentialHeaders {
    return switch (client_protocol) {
        .anthropic_messages => .bearer_or_x_api_key,
        .openai_chat, .mcp_jsonrpc => .bearer,
    };
}

pub fn authenticateCompleteHead(shard: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, session: *client_session.ClientSession) shard_mod.DispatchResult {
    if (session.authenticated_gateway != null) return .pending;
    const head = (http.parseHead(session.read_buf.items) catch {
        write_path.closeSession(shard, allocator, session_id);
        return .closed;
    }) orelse return .pending;
    // Match the route exactly once and stamp the client protocol for every
    // forwarded class so the head-auth 401 body is JSON-RPC for MCP.
    const matched_route = endpoints.route(head.request);
    switch (matched_route) {
        .local => return .pending,
        .forwarded_chat => session.client_protocol = .openai_chat,
        .forwarded_messages => session.client_protocol = .anthropic_messages,
        .forwarded_mcp => session.client_protocol = .mcp_jsonrpc,
    }
    const authenticated = shard.authenticator.authenticate(allocator, head.request, credentialHeaders(session.client_protocol)) catch {
        const unauthorized = write_path.unauthorized(session.client_protocol, allocator, false) catch {
            write_path.closeSession(shard, allocator, session_id);
            return .closed;
        };
        write_path.commitTerminal(shard, allocator, session, session_id, .owned(unauthorized, 0), false);
        return .handled;
    };
    session.authenticated_gateway = authenticated.handle;
    if (session.authenticated_credential_id.len > 0) allocator.free(session.authenticated_credential_id);
    session.authenticated_credential_id = authenticated.credential_id;
    return .pending;
}

// Fused inline forwarding: prepare a small body on this shard thread and
// admit it directly to the shard's own transport. Local responses (400/404)
// commit immediately; upstream requests receive a fresh shard-local
// token and never cross a thread boundary. `route_meta` (when present) is
// owned by the caller and consumed by the preparer on every outcome.
pub fn prepareAndStartUpstream(shard: *GatewayShard, allocator: std.mem.Allocator, session_id: types.SessionId, session: *client_session.ClientSession, gateway: virtual_gateway.Handle, body: forwarding.OwnedBody, keep_alive: bool, route_meta: ?messages.RouteMeta) shard_mod.DispatchResult {
    const m_metrics = admission.beginInlineMetrics(shard, gateway, body.len(), keep_alive);
    // The preparation callbacks borrow the gateway handle; the caller
    // releases it after preparation on every result path.
    const preparation = shard.preparation_pool.prepare(allocator, gateway, session.client_protocol, route_meta, body, keep_alive) catch |err| {
        gateway.deinit();
        if (err == error.UpstreamSaturated) {
            // One row per request: drop the inline preparation record and
            // let `recordLocalFailure` submit the synthetic `.saturated`
            // row (with the 503 status), matching the completion path.
            if (m_metrics) |record| record.destroy();
            session.token = null;
            metrics.recordLocalFailure(shard, allocator, session, .saturated, 503);
            const unavailable = write_path.errorBody(session.client_protocol, .unavailable, allocator, keep_alive) catch {
                write_path.closeSession(shard, allocator, session_id);
                return .closed;
            };
            write_path.commitTerminal(shard, allocator, session, session_id, .owned(unavailable, 0), keep_alive);
            return .handled;
        }
        if (m_metrics) |record| record.outcome = .preparation_error;
        metrics.acceptMetrics(session, m_metrics);
        write_path.closeSession(shard, allocator, session_id);
        return .closed;
    };
    gateway.deinit();
    switch (preparation) {
        .response => |local| {
            if (m_metrics) |record| {
                record.t_prepare_ns = sys.monotonicNs();
                record.downstream_status = write_path.responseStatus(local.body);
                record.outcome = forwarding.outcomeOfFailure(local.failure.kind);
                // See `preparation_pool.zig` prepareRequest: the failure's
                // attribution must be `.local` or the borrowed name slices
                // would dangle (this stamp site retains no generation). The
                // assert keeps a future non-local failure loud.
                std.debug.assert(local.failure.attribution == .local);
                record.setAttribution(local.failure.attribution, .{});
            }
            metrics.acceptMetrics(session, m_metrics);
            write_path.commitTerminal(shard, allocator, session, session_id, .owned(local.body, 0), keep_alive);
            return .handled;
        },
        .upstream => |prepared_value| {
            var prepared = prepared_value;
            if (m_metrics) |record| {
                record.t_prepare_ns = sys.monotonicNs();
                record.setAttribution(prepared.operation.attribution(), prepared.runtime_handle);
                record.streaming = prepared.operation.streaming();
            }
            prepared.metrics = m_metrics;
            const request_id = shard.preparation_pool.freshRequestId() catch {
                if (prepared.metrics) |record| {
                    record.destroy();
                    prepared.metrics = null;
                }
                prepared.deinit(allocator);
                write_path.closeSession(shard, allocator, session_id);
                return .closed;
            };
            const context = messages.RequestContext{
                .token = .{ .request_id = request_id, .preparer_id = shard.id },
                .shard_id = shard.id,
                .session_id = session_id,
                .keep_alive = keep_alive,
            };
            session.token = context.token;
            shard.preparation_pool.instrument.count("inline_preparations");
            admission.tryStartUpstreamTransfer(shard, allocator, .{ .context = context, .prepared = prepared });
            return .handled;
        },
    }
}

pub fn armReading(shard: *GatewayShard, session: *client_session.ClientSession, session_id: types.SessionId) !void {
    // Small wrappers are marked inline so the call boundary disappears in hot
    // builds while keeping event-loop code readable.
    try shard.epoll.add(session.fd, session_id, linux.EPOLL.IN | linux.EPOLL.RDHUP);
    session.epoll_interest = .reading;
}

pub fn setInterest(shard: *GatewayShard, session: *client_session.ClientSession, session_id: types.SessionId, interest: client_session.EpollInterest) !void {
    // The cached mask changes only after a successful MOD. This makes every
    // output transition explicit: appending to an already write-armed stream
    // cannot issue another syscall, while paused -> writing always does.
    if (session.epoll_interest == interest) return;
    const events: u32 = switch (interest) {
        .reading => linux.EPOLL.IN | linux.EPOLL.RDHUP,
        .paused => linux.EPOLL.RDHUP,
        .writing => linux.EPOLL.OUT | linux.EPOLL.RDHUP,
    };
    try shard.epoll.mod(session.fd, session_id, events);
    session.epoll_interest = interest;
    if (builtin.is_test) shard.epoll_mod_count += 1;
}
