const std = @import("std");
const curl = @import("../curl.zig");
const messages = @import("../messages.zig");
const sys = @import("kosmoy-gateway-platform").linux;
const records = @import("kosmoy-gateway-telemetry");
const http = @import("kosmoy-gateway-http");
const catalog = @import("kosmoy-gateway-catalog");
const c = curl.c;
const transport_mod = @import("transport.zig");
const UpstreamTransport = transport_mod.UpstreamTransport;
const UpstreamTransferPoolStats = transport_mod.UpstreamTransferPoolStats;
const callbacks = @import("callbacks.zig");
const curl_config = @import("curl_config.zig");

const max_quota_error_body_bytes = 16 * 1024;
const QuotaErrorEnvelope = struct {
    @"error": struct {
        code: ?[]const u8 = null,
        type: ?[]const u8 = null,
    },
};

// One active or idle transfer slot: a reusable CURL easy handle plus the
// request-scoped state (prepared body, headers, credit, delivery flags).
// Owned by the shard-local `UpstreamTransport`; slots are recycled in place so
// the invariant userdata (`CURLOPT_PRIVATE`, callback data) never changes
// address while the easy handle lives.

// Bounded slot-owned scratch for composing the MCP upstream header list. Each
// forwarded client line (`name: value` plus its NUL) is no longer than the
// same header in the downstream request head (`Name:value` plus CRLF), so all
// forwarded lines together fit in the request-head bound. The rest is the
// catalog auth line, the `content-type: application/json` fallback and
// `expect:` with their NULs; see docs/reference/limits.md.
pub const max_mcp_header_scratch_bytes = http.max_header_bytes + catalog.max_mcp_auth_line_bytes + 64;

// Maximum number of header lines one MCP request can send: content-type,
// accept, auth, mcp-session-id, mcp-protocol-version, last-event-id, expect.
pub const max_mcp_header_nodes = 7;

// Maximum number of header lines one model request with client passthrough
// headers can send: content-type, auth, anthropic-version, anthropic-beta,
// expect.
pub const max_passthrough_header_nodes = 5;

// The lazy MCP sidecar: the slot-owned buffers that only an
// MCP request needs. In the pre-sidecar design every `UpstreamTransfer` carried
// this ~20 KiB embedded (16 KiB header scratch + inline node pool + 4 KiB
// session-id capture), so 512 idle slots retained ~10 MiB/shard even on a
// gateway that never served an MCP request. The sidecar is allocated on first
// MCP use, retained in a bounded per-shard idle pool (`max_idle_mcp_sidecars`,
// default 64), zeroed/reset between requests, and freed when the slot is
// destroyed or the pool is over its cap.
pub const McpSidecar = struct {
    header_scratch: [max_mcp_header_scratch_bytes]u8 = undefined,
    header_nodes: [max_mcp_header_nodes]c.curl_slist = undefined,
    session_id_buffer: [messages.max_mcp_session_id_bytes]u8 = undefined,

    // Zero every request-carrying buffer so a recycled sidecar can never leak a
    // previous request's header lines, node chain or captured session id.
    // `header_nodes` (two pointers per node) is byte-zeroed too: the chain is
    // always rebuilt from a null head and every node's data/next is overwritten
    // before linking, but zeroing makes the "never leaks a previous request"
    // hygiene claim airtight for zero cost (80 B on the recycle path, MCP only).
    fn reset(self: *McpSidecar) void {
        @memset(&self.header_scratch, 0);
        @memset(std.mem.asBytes(&self.header_nodes), 0);
        @memset(&self.session_id_buffer, 0);
    }
};

pub const UpstreamTransfer = struct {
    allocator: std.mem.Allocator,
    context: ?messages.RequestContext = null,
    prepared: ?messages.PreparedRequest = null,
    easy: *c.CURL,
    sink: transport_mod.EventSink,
    engine: ?*UpstreamTransport = null,
    headers: ?*c.curl_slist = null,
    // True when `headers` points at a heap curl_slist built with
    // curl_slist_append (chat/messages cache) that must be released with
    // curl_slist_free_all; false for the slot-owned inline MCP node pool,
    // which is never heap-freed (it is rewritten in place).
    headers_owned: bool = false,
    header_cache_key: messages.ProviderCacheId = .{},
    // The compiled upstream target this transfer is charged against for the
    // per-target isolation cap. Mirrors the prepared operation's cache
    // key; stored separately because the MCP header path deliberately resets
    // `header_cache_key` to the invalid sentinel.
    target_key: messages.ProviderCacheId = .{},
    // Lazily-acquired MCP sidecar. Null for every chat/messages
    // transfer and for idle slots that never served MCP; allocated on first
    // MCP use and returned to the engine's bounded idle pool on recycle (or
    // freed when the pool is full / the slot is destroyed). See `McpSidecar`.
    sidecar: ?*McpSidecar = null,
    // Per-request header chain for a model request that carries client
    // passthrough headers (Anthropic `anthropic-version`/`anthropic-beta`).
    // The nodes live in `passthrough_nodes` and point at static lines, the
    // borrowed catalog auth/extra lines and the prepared request's owned
    // passthrough lines, so building it allocates nothing and the cached
    // provider list in `headers` stays intact for later requests. Null when
    // the request uses `headers`; never heap-freed.
    passthrough_headers: ?*c.curl_slist = null,
    passthrough_nodes: [max_passthrough_header_nodes]c.curl_slist = undefined,
    status: u16 = 0,
    content_type: messages.ContentType = .octet_stream,
    headers_complete: bool = false,
    head_emitted: bool = false,
    paused: bool = false,
    credit: usize = messages.initial_credit,
    inflight_chunks: usize = 0,
    total_bytes: usize = 0,
    buffered_body: std.ArrayListUnmanaged(u8) = .empty,
    // The captured `mcp-session-id` response header borrows the sidecar's
    // `session_id_buffer` (when the upstream sent one and a sidecar exists).
    // The response event borrows this buffer, valid until the event is
    // consumed on the shard thread — the slot is only recycled after the
    // terminal event is consumed. Never heap-allocated.
    session_id_header: ?[]const u8 = null,
    // Best-effort telemetry record for the in-flight request. Moved out of the
    // prepared request at begin(); ownership transfers to the terminal event.
    metrics: ?*records.RequestMetrics = null,
    // Streaming body chunks emitted downstream, for the telemetry record.
    stream_chunks: u32 = 0,
    usage_sse: records.UsageSseAccumulator = .{},
    callback_error: ?anyerror = null,
    active_index: usize = 0,
    detached: bool = false,
    cancel_requested: bool = false,
    status_updated: bool = false,
    error_buffer: [c.CURL_ERROR_SIZE]u8 = [_]u8{0} ** c.CURL_ERROR_SIZE,

    pub fn begin(self: *UpstreamTransfer, context: messages.RequestContext, prepared: messages.PreparedRequest, active_index: usize) void {
        std.debug.assert(self.context == null and self.prepared == null);
        // Stamp the upstream protocol before any event is emitted: the value
        // then rides every completion so the shard can pick the usage parser
        // without any provider state. The routed client protocol is validated
        // against the resolved upstream protocol at preparation; the assert
        // guards every construction path.
        std.debug.assert(messages.validateCompatibility(prepared.client_protocol, prepared.upstream_protocol));
        var stamped_context = context;
        stamped_context.upstream_protocol = prepared.upstream_protocol;
        self.context = stamped_context;
        self.prepared = prepared;
        self.target_key = prepared.operation.cacheKey();
        self.active_index = active_index;
        self.status = 0;
        self.content_type = .octet_stream;
        self.headers_complete = false;
        self.head_emitted = false;
        self.paused = false;
        self.credit = messages.initial_credit;
        self.inflight_chunks = 0;
        self.total_bytes = 0;
        self.stream_chunks = 0;
        self.usage_sse.reset(self.allocator);
        self.callback_error = null;
        self.detached = false;
        self.cancel_requested = false;
        self.status_updated = false;
        // A recycled slot must not carry the previous request's captured
        // session-id borrow; `releaseRequest` normally dropped it, but
        // defensive for every recycle path.
        self.session_id_header = null;
        // Take the telemetry record out of the stored prepared request so the
        // transfer owns it; prepared.deinit then never double-frees it.
        self.metrics = prepared.metrics;
        if (self.metrics) |metrics| metrics.t_transfer_start_ns = sys.monotonicNs();
        self.prepared.?.metrics = null;
        @memset(&self.error_buffer, 0);
        std.debug.assert(self.buffered_body.items.len == 0);
    }

    // Ensure the slot holds an MCP sidecar, taking one from the engine's
    // bounded idle pool or allocating fresh. This is the "MCP active admission
    // reserves one before easy configuration" step: `prepareMcpHeaders` calls
    // it before composing any header line.
    pub fn ensureSidecar(self: *UpstreamTransfer) !void {
        if (self.sidecar != null) return;
        const engine = self.engine orelse return error.TransportUnavailable;
        if (engine.idle_mcp_sidecars.pop()) |sidecar| {
            self.sidecar = sidecar;
            return;
        }
        self.sidecar = try self.allocator.create(McpSidecar);
    }

    // Reset the sidecar and return it to the engine's bounded idle pool. The
    // pool cap (`max_idle_mcp_sidecars`) bounds retained non-MCP memory; an
    // over-cap return frees the sidecar.
    pub fn returnSidecar(self: *UpstreamTransfer) void {
        const sidecar = self.sidecar orelse return;
        self.sidecar = null;
        const engine = self.engine orelse {
            self.allocator.destroy(sidecar);
            return;
        };
        sidecar.reset();
        if (engine.idle_mcp_sidecars.items.len < engine.max_idle_mcp_sidecars) {
            engine.idle_mcp_sidecars.append(engine.allocator, sidecar) catch {
                self.allocator.destroy(sidecar);
            };
        } else {
            self.allocator.destroy(sidecar);
        }
    }

    pub fn configureInvariant(self: *UpstreamTransfer) !void {
        // The upstream method is per-request (POST for chat/messages; MCP also
        // uses GET/DELETE), so `CURLOPT_POST`/`CURLOPT_CUSTOMREQUEST` are set
        // in configureRequest and reset in clearRequestOptions.
        //
        // There is deliberately no low-speed abort (`CURLOPT_LOW_SPEED_*`):
        // libcurl applies it while waiting for the response head too, so it
        // would fail a completion that takes long to produce its head and a
        // stream with a long silent gap well before the absolute deadline set
        // in configureRequest, which alone bounds a transfer after connect.
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_HTTP_VERSION, @as(c_long, c.CURL_HTTP_VERSION_1_1)));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, 5000)));
        // libcurl honors the proxy environment (`HTTPS_PROXY`, ...). Without
        // this option a proxy's CONNECT response reaches the header and write
        // callbacks as if the provider had sent it: its status line and blank
        // line would complete `status`/`headers_complete` before the provider
        // answered, so a refused tunnel, an origin TLS failure or a silent
        // origin would look like a post-head failure.
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_SUPPRESS_CONNECT_HEADERS, @as(c_long, 1)));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_FOLLOWLOCATION, @as(c_long, 0)));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_SSL_VERIFYPEER, @as(c_long, 1)));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_SSL_VERIFYHOST, @as(c_long, 2)));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_TCP_KEEPALIVE, @as(c_long, 1)));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_TCP_NODELAY, @as(c_long, 1)));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_NOSIGNAL, @as(c_long, 1)));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_ACCEPT_ENCODING, ""));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_HTTP_CONTENT_DECODING, @as(c_long, 1)));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_HEADERFUNCTION, callbacks.headerCallback));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_WRITEFUNCTION, callbacks.writeCallback));
        // Callbacks and the slot-owned userdata never change for the lifetime of
        // this slot: every option here points at `self`, which is per-shard and
        // recycled without changing address. Setting them once avoids four
        // curl_easy_setopt calls on every request in configureRequest.
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_HEADERDATA, self));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_WRITEDATA, self));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_ERRORBUFFER, &self.error_buffer));
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_PRIVATE, self));
    }

    pub fn configureRequest(self: *UpstreamTransfer, stats: *UpstreamTransferPoolStats) !void {
        const prepared = self.prepared.?;
        try self.prepareHeaders(prepared, stats);
        // Only request-varying options belong here. Callback userdata
        // (HEADERDATA/WRITEDATA/ERRORBUFFER/PRIVATE) is configured once in
        // configureInvariant because it always points at this slot; body,
        // method, URL and the absolute deadline must be set per request because
        // they change between requests.
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_URL, prepared.operation.url().ptr));
        try self.configureMethod(prepared);
        // Absolute upstream deadline: every transfer fails after this
        // elapsed time, before or after the response head. Cleared on recycle.
        if (self.engine) |engine| {
            try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_TIMEOUT_MS, @as(c_long, @intCast(engine.upstream_deadline_ms))));
        }
        if (!prepared.operation.cacheKey().valid()) return error.InvalidHeaderCacheKey;
        try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_HTTPHEADER, self.passthrough_headers orelse self.headers));
    }

    // Set the upstream method and request body. POST sends the prepared body;
    // GET and DELETE are bodyless. GET/DELETE set `CURLOPT_CUSTOMREQUEST` so
    // the wire method is exact even when a recycled slot still carries the
    // residual POST state (libcurl keeps POST mode after a POSTed request;
    // clearing `CURLOPT_POST`/`POSTFIELDS` alone is not enough to switch back).
    // POST clears `CURLOPT_CUSTOMREQUEST` so the curl default applies.
    fn configureMethod(self: *UpstreamTransfer, prepared: messages.PreparedRequest) !void {
        switch (prepared.operation.method()) {
            .post => {
                try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_POST, @as(c_long, 1)));
                try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_POSTFIELDS, prepared.body.ptr()));
                try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_POSTFIELDSIZE_LARGE, @as(c.curl_off_t, @intCast(prepared.body.len()))));
                try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_CUSTOMREQUEST, @as(?[*:0]const u8, null)));
            },
            .get => {
                try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_POST, @as(c_long, 0)));
                try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_POSTFIELDS, @as(?*const anyopaque, null)));
                try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_POSTFIELDSIZE_LARGE, @as(c.curl_off_t, 0)));
                try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_CUSTOMREQUEST, "GET"));
            },
            .delete => {
                try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_POST, @as(c_long, 0)));
                try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_POSTFIELDS, @as(?*const anyopaque, null)));
                try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_POSTFIELDSIZE_LARGE, @as(c.curl_off_t, 0)));
                try curl_config.easyCheck(c.curl_easy_setopt(self.easy, c.CURLOPT_CUSTOMREQUEST, "DELETE"));
            },
        }
    }

    fn prepareHeaders(self: *UpstreamTransfer, prepared: messages.PreparedRequest, stats: *UpstreamTransferPoolStats) !void {
        self.passthrough_headers = null;
        const model_operation = switch (prepared.operation) {
            // MCP header lists are always rebuilt: the session id varies per
            // request, so the slot cache is never consulted for `.mcp`.
            .mcp => return self.prepareMcpHeaders(prepared, stats),
            .model => |operation| operation,
        };
        // Client passthrough headers vary per request: link a per-request
        // chain and leave the cached provider list untouched.
        if (model_operation.anthropic_headers.present()) {
            self.passthrough_headers = self.linkPassthroughHeaders(model_operation);
            stats.header_lists_built += 1;
            return;
        }
        if (self.headers != null and self.headers_owned and self.header_cache_key.eql(prepared.operation.cacheKey())) {
            stats.header_lists_reused += 1;
            return;
        }
        self.releaseHeaderList(stats);
        var headers: ?*c.curl_slist = null;
        errdefer if (headers) |list| c.curl_slist_free_all(list);
        try curl_config.appendHeader(&headers, "content-type: application/json");
        try curl_config.appendHeader(&headers, prepared.operation.authHeaderLine().ptr);
        if (prepared.operation.extraHeaderLine().len > 0) try curl_config.appendHeader(&headers, prepared.operation.extraHeaderLine().ptr);
        try curl_config.appendHeader(&headers, "expect:");
        self.headers = headers;
        self.headers_owned = true;
        self.header_cache_key = prepared.operation.cacheKey();
        stats.header_lists_built += 1;
    }

    // Link the per-request header chain of a model request with client
    // passthrough headers into `passthrough_nodes`: content-type, the catalog
    // auth line, the client's `anthropic-version` (replacing the account's
    // default version line) or else the account's extra line, the client's
    // `anthropic-beta`, and `expect:`. The client's `Authorization` never
    // appears: the catalog auth line is the only credential that crosses.
    // libcurl only reads the node data; every line outlives the transfer (the
    // prepared request is freed after `clearRequestOptions` detached the list).
    fn linkPassthroughHeaders(self: *UpstreamTransfer, operation: messages.PreparedModelOperation) *c.curl_slist {
        const client = operation.anthropic_headers;
        const extra = operation.target.extra_header_line;
        const replaces_extra = client.version_line.len > 0 and std.ascii.startsWithIgnoreCase(extra, "anthropic-version:");
        const candidates = [_][:0]const u8{
            "content-type: application/json",
            operation.target.auth_header_line,
            if (replaces_extra) "" else extra,
            client.version_line,
            client.beta_line,
            "expect:",
        };
        var count: usize = 0;
        for (candidates) |line| {
            if (line.len == 0) continue;
            std.debug.assert(count < self.passthrough_nodes.len);
            self.passthrough_nodes[count] = .{ .data = @constCast(line.ptr), .next = null };
            if (count > 0) self.passthrough_nodes[count - 1].next = &self.passthrough_nodes[count];
            count += 1;
        }
        return &self.passthrough_nodes[0];
    }

    // Free a heap-owned slist (chat/messages cache) if one is held, and reset
    // the slot header state. Inline MCP nodes are sidecar-owned and are never
    // freed here; they are rewritten in place by the next `prepareMcpHeaders`.
    fn releaseHeaderList(self: *UpstreamTransfer, stats: *UpstreamTransferPoolStats) void {
        if (self.headers_owned) {
            if (self.headers) |headers| {
                c.curl_slist_free_all(headers);
                stats.header_lists_freed += 1;
            }
        }
        self.headers = null;
        self.headers_owned = false;
        self.header_cache_key = .{};
    }

    // MCP passthrough header list. The client's `Content-Type` (when present)
    // is forwarded verbatim; POST without one falls back to
    // `application/json`. The client's `Accept`, `Mcp-Session-Id`,
    // `MCP-Protocol-Version` and `Last-Event-ID` are forwarded when present.
    // The catalog auth line is appended when non-empty
    // (empty MCP servers send no auth). The client's `Authorization` and
    // `x-mcp-servers` headers never appear here: the catalog auth line is the
    // only credential that crosses. The lines are composed into the lazy
    // sidecar's scratch buffer with NUL terminators and wired into its inline
    // node pool — ZERO heap allocations on the MCP request path (chat/messages
    // keep their cached heap slist). The inline nodes are read-only to libcurl
    // for the whole transfer (the same property the cached chat slist relies
    // on) and are only rewritten by the next MCP configureRequest, after the
    // slot was recycled. The sidecar is acquired here (MCP active admission
    // reserves one before easy configuration).
    fn prepareMcpHeaders(self: *UpstreamTransfer, prepared: messages.PreparedRequest, stats: *UpstreamTransferPoolStats) !void {
        self.releaseHeaderList(stats);
        // Never cache an MCP-built list in the slot header cache. The MCP path
        // always rebuilds, and storing the MCP key here would let a later
        // chat/messages request with the same (generation_id, provider_ordinal)
        // — guaranteed at ordinal 0 on the common single-provider/single-MCP
        // gateway — reuse this list: wrong or absent upstream auth, plus the
        // client's Accept/Content-Type/Mcp-Session-Id leaking to the chat
        // upstream. The invalid sentinel forces the non-MCP path to rebuild.
        self.header_cache_key = .{};

        const mcp_operation = switch (prepared.operation) {
            .mcp => |operation| operation,
            .model => unreachable,
        };
        try self.ensureSidecar();
        const sidecar = self.sidecar.?;

        var cursor: usize = 0;
        var node_count: usize = 0;
        var head: ?*c.curl_slist = null;
        var tail: ?*c.curl_slist = null;
        if (mcp_operation.content_type.len > 0) {
            try self.appendMcpHeaderLine(sidecar, &cursor, &node_count, &head, &tail, "content-type: ", mcp_operation.content_type);
        } else if (mcp_operation.method == .post) {
            try self.appendMcpHeaderLine(sidecar, &cursor, &node_count, &head, &tail, "content-type: ", "application/json");
        }
        if (mcp_operation.accept.len > 0) {
            try self.appendMcpHeaderLine(sidecar, &cursor, &node_count, &head, &tail, "accept: ", mcp_operation.accept);
        }
        if (mcp_operation.target.auth_header_line.len > 0) {
            try self.appendMcpHeaderLine(sidecar, &cursor, &node_count, &head, &tail, "", mcp_operation.target.auth_header_line);
        }
        if (mcp_operation.session_id.len > 0) {
            try self.appendMcpHeaderLine(sidecar, &cursor, &node_count, &head, &tail, "mcp-session-id: ", mcp_operation.session_id);
        }
        if (mcp_operation.protocol_version.len > 0) {
            try self.appendMcpHeaderLine(sidecar, &cursor, &node_count, &head, &tail, "mcp-protocol-version: ", mcp_operation.protocol_version);
        }
        if (mcp_operation.last_event_id.len > 0) {
            try self.appendMcpHeaderLine(sidecar, &cursor, &node_count, &head, &tail, "last-event-id: ", mcp_operation.last_event_id);
        }
        try self.appendMcpHeaderLine(sidecar, &cursor, &node_count, &head, &tail, "expect:", "");
        self.headers = head;
        self.headers_owned = false;
        stats.header_lists_built += 1;
    }

    // Compose one NUL-terminated header line into the sidecar scratch buffer
    // and append an inline node to the chain. `node_count` is the number of
    // lines composed so far and is capped by `max_mcp_header_nodes`.
    fn appendMcpHeaderLine(
        self: *UpstreamTransfer,
        sidecar: *McpSidecar,
        cursor: *usize,
        node_count: *usize,
        head: *?*c.curl_slist,
        tail: *?*c.curl_slist,
        prefix: []const u8,
        value: []const u8,
    ) !void {
        _ = self;
        const start = cursor.*;
        const total = prefix.len + value.len;
        const end = start + total;
        if (end + 1 > sidecar.header_scratch.len) return error.McpHeaderScratchExhausted;
        @memcpy(sidecar.header_scratch[start .. start + prefix.len], prefix);
        @memcpy(sidecar.header_scratch[start + prefix.len .. end], value);
        sidecar.header_scratch[end] = 0;
        cursor.* = end + 1;
        std.debug.assert(node_count.* < sidecar.header_nodes.len);
        const node = &sidecar.header_nodes[node_count.*];
        node_count.* += 1;
        node.data = &sidecar.header_scratch[start];
        node.next = null;
        if (head.* == null) {
            head.* = node;
            tail.* = node;
        } else {
            tail.*.?.next = node;
            tail.* = node;
        }
    }

    pub fn clearRequestOptions(self: *UpstreamTransfer) bool {
        // Only request-varying options are cleared. The callback userdata options
        // (HEADERDATA/WRITEDATA/ERRORBUFFER/PRIVATE) always point at this slot,
        // which lives as long as the easy handle; curl_easy_cleanup in destroySlot
        // runs first, so no callback can observe a freed UpstreamTransfer.
        var clean = true;
        clean = curl_config.clearOption(self.easy, c.CURLOPT_POST, @as(c_long, 0)) and clean;
        clean = curl_config.clearOption(self.easy, c.CURLOPT_CUSTOMREQUEST, @as(?[*:0]const u8, null)) and clean;
        clean = curl_config.clearOption(self.easy, c.CURLOPT_POSTFIELDS, @as(?*const anyopaque, null)) and clean;
        clean = curl_config.clearOption(self.easy, c.CURLOPT_POSTFIELDSIZE_LARGE, @as(c.curl_off_t, 0)) and clean;
        clean = curl_config.clearOption(self.easy, c.CURLOPT_HTTPHEADER, @as(?*c.curl_slist, null)) and clean;
        clean = curl_config.clearOption(self.easy, c.CURLOPT_URL, @as(?*const anyopaque, null)) and clean;
        // The absolute deadline is per-request: reset it to the curl default
        // (no timeout) so a recycled slot never carries the previous deadline.
        clean = curl_config.clearOption(self.easy, c.CURLOPT_TIMEOUT_MS, @as(c_long, 0)) and clean;
        // The per-request passthrough chain points into the prepared request,
        // which `releaseRequest` frees next.
        self.passthrough_headers = null;
        return clean;
    }

    pub fn releaseRequest(self: *UpstreamTransfer) void {
        self.usage_sse.reset(self.allocator);
        self.releaseBufferedCapacity();
        self.buffered_body.deinit(self.allocator);
        self.buffered_body = .empty;
        // A probe reservation still held (no status update ran, e.g. a
        // cancelled or rolled-back transfer) is released by the destructor.
        if (self.prepared) |prepared| prepared.deinit(self.allocator);
        self.prepared = null;
        self.context = null;
        // Drop the captured session-id borrow (it points into the slot-owned
        // buffer, so nothing is freed) and the telemetry record if a terminal
        // event never consumed it.
        self.session_id_header = null;
        if (self.metrics) |metrics| {
            metrics.destroy();
            self.metrics = null;
        }
    }

    pub fn emitHead(self: *UpstreamTransfer) !void {
        if (self.head_emitted) return;
        if (!self.headers_complete or self.status < 100 or self.status > 599) return error.InvalidUpstreamStatus;
        if (self.metrics) |metrics| metrics.t_first_byte_ns = sys.monotonicNs();
        // Move the captured session-id borrow into the event at the single
        // point the event is formed; the slot view is nulled so `releaseRequest`
        // does not observe it twice. The borrow stays valid until the event is
        // consumed (the slot is only recycled after the terminal event), so an
        // emit error needs no free.
        const session_id = self.session_id_header;
        self.session_id_header = null;
        try self.emitEvent(.{ .response_head = .{
            .status = self.status,
            .content_type = self.content_type,
            .chunked = callbacks.bodyAllowed(self.status),
            .session_id = session_id,
        } }, null);
        self.head_emitted = true;
    }

    pub fn finish(self: *UpstreamTransfer, code: c.CURLcode) void {
        if (self.metrics) |metrics| {
            const now = sys.monotonicNs();
            metrics.t_transfer_end_ns = now;
            metrics.upstream_status = self.status;
            metrics.response_body_bytes = self.total_bytes;
            metrics.stream_chunks = self.stream_chunks;
            metrics.usage = self.usage_sse.usage;
            metrics.raw_usage = self.usage_sse.raw_usage;
            self.usage_sse.raw_usage = .{};
            if (metrics.usage.present) metrics.usage.finish();
            // A token counter the backend cannot store (negative, fractional
            // or above maxInt(i64)) cannot be priced; report the captured
            // usage as overflow so the backend never receives or prices it.
            if (metrics.usage.overflowed) metrics.raw_usage.overflow(metrics.allocator);
        }
        const failed = code != c.CURLE_OK or self.callback_error != null;
        if (failed) {
            // Only a transport failure before the provider's response head
            // says the remote is unreachable. Once a complete head arrived the
            // provider answered: a later timeout (the gateway's own deadline),
            // truncation or receive error is neutral, so one long stream
            // cannot flip routing to a fallback remote.
            if (self.callback_error == null and !self.headers_complete and isRemoteTransportFailure(code)) self.updateRemoteFailure() else self.updateRemoteNeutral();
            return self.emitFailure(failureReason(code));
        }
        if (!self.prepared.?.operation.streaming()) {
            const quota_exhausted = self.definitiveQuotaExhaustion();
            self.emitBuffered() catch {
                self.updateRemoteNeutral();
                return self.emitFailure(.other);
            };
            self.updateRemoteHttp(quota_exhausted);
            return;
        }
        // Streaming operation whose upstream returned a buffered error (>= 400):
        // the write callback stored the body, so emit it as a buffered response
        // and classify definitive quota exhaustion. A genuine SSE stream has an
        // empty buffered body and takes the normal head/end path.
        if (self.buffered_body.items.len > 0) {
            const quota_exhausted = self.definitiveQuotaExhaustion();
            self.emitBuffered() catch {
                self.updateRemoteNeutral();
                return self.emitFailure(.other);
            };
            self.updateRemoteHttp(quota_exhausted);
            return;
        }
        self.emitHead() catch {
            self.updateRemoteNeutral();
            return self.emitFailure(.other);
        };
        if (self.cancel_requested) return;
        self.emitEnd() catch {
            self.updateRemoteNeutral();
            return self.emitFailure(.other);
        };
        self.updateRemoteHttp(false);
    }

    // Map a curl completion code to the failure reason. The absolute deadline
    // and the connect timeout surface as `CURLE_OPERATION_TIMEDOUT`;
    // `callback_error` failures are never attributed to the deadline.
    fn failureReason(code: c.CURLcode) messages.FailureReason {
        return if (code == c.CURLE_OPERATION_TIMEDOUT) .timeout else .other;
    }

    fn isRemoteTransportFailure(code: c.CURLcode) bool {
        return switch (code) {
            c.CURLE_COULDNT_RESOLVE_PROXY,
            c.CURLE_COULDNT_RESOLVE_HOST,
            c.CURLE_COULDNT_CONNECT,
            c.CURLE_OPERATION_TIMEDOUT,
            c.CURLE_SSL_CONNECT_ERROR,
            c.CURLE_GOT_NOTHING,
            c.CURLE_SEND_ERROR,
            c.CURLE_RECV_ERROR,
            c.CURLE_PARTIAL_FILE,
            c.CURLE_SSL_CERTPROBLEM,
            c.CURLE_PEER_FAILED_VERIFICATION,
            c.CURLE_SSL_CIPHER,
            => true,
            else => false,
        };
    }

    fn updateRemoteHttp(self: *UpstreamTransfer, definitive_quota_exhaustion: bool) void {
        if (self.status_updated) return;
        self.status_updated = true;
        const operation = switch (self.prepared.?.operation) {
            .model => |operation| operation,
            .mcp => return,
        };
        if (operation.target.status) |status| {
            status.completeHttp(self.status, definitive_quota_exhaustion, self.firstByteMicros(), @intCast(sys.monotonicNs() / std.time.ns_per_s));
        }
        self.releaseOwnedProbe();
    }

    // Time from transfer start to the first response byte, as measured by
    // libcurl for this transfer (reset for every transfer on a reused slot).
    // For a streaming response it is the time to the head and first event,
    // independent of the output length. A non-streaming provider sends its
    // head only after generating the whole completion, so there it tracks the
    // generation time. Both feed one EWMA: sampling streams only would leave a
    // non-streaming workload unmeasured. 0 when unavailable.
    fn firstByteMicros(self: *UpstreamTransfer) u64 {
        var first_byte_us: c.curl_off_t = 0;
        curl_config.easyCheck(c.curl_easy_getinfo(self.easy, c.CURLINFO_STARTTRANSFER_TIME_T, &first_byte_us)) catch return 0;
        return @intCast(@max(first_byte_us, 0));
    }

    fn updateRemoteFailure(self: *UpstreamTransfer) void {
        if (self.status_updated) return;
        self.status_updated = true;
        const operation = switch (self.prepared.?.operation) {
            .model => |operation| operation,
            .mcp => return,
        };
        if (operation.target.status) |status| status.completeTransportFailure(@intCast(sys.monotonicNs() / std.time.ns_per_s));
        self.releaseOwnedProbe();
    }

    fn updateRemoteNeutral(self: *UpstreamTransfer) void {
        if (self.status_updated) return;
        self.status_updated = true;
        switch (self.prepared.?.operation) {
            .model => |operation| if (operation.holds_probe) {
                if (operation.target.status) |status| status.completeInconclusiveProbe(@intCast(sys.monotonicNs() / std.time.ns_per_s));
            },
            .mcp => {},
        }
        self.releaseOwnedProbe();
    }

    // Release the remote's probe reservation after the status update, only
    // when this request's selection reserved it. A request that does not own
    // the probe never clears another request's reservation.
    fn releaseOwnedProbe(self: *UpstreamTransfer) void {
        switch (self.prepared.?.operation) {
            .model => |*operation| operation.releaseProbe(),
            .mcp => {},
        }
    }

    // Classification is limited to an already-buffered small JSON error. It
    // uses fixed stack-backed parser storage and never retains or allocates a
    // second body. Generic 429/rate-limit responses remain quota-neutral.
    fn definitiveQuotaExhaustion(self: *UpstreamTransfer) bool {
        if (self.status != 429 or self.content_type != .application_json) return false;
        const body = self.buffered_body.items;
        if (body.len == 0 or body.len > max_quota_error_body_bytes) return false;
        if (self.prepared.?.upstream_protocol != .openai_chat) return false;
        var scratch: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&scratch);
        var parsed = std.json.parseFromSlice(QuotaErrorEnvelope, fixed.allocator(), body, .{
            .ignore_unknown_fields = true,
            .max_value_len = 1024,
        }) catch return false;
        defer parsed.deinit();
        const provider_error = parsed.value.@"error";
        return if (provider_error.code) |code|
            std.mem.eql(u8, code, "insufficient_quota")
        else if (provider_error.type) |error_type|
            std.mem.eql(u8, error_type, "insufficient_quota")
        else
            false;
    }

    fn emitBuffered(self: *UpstreamTransfer) !void {
        if (!self.headers_complete or self.status < 100 or self.status > 599) return error.InvalidUpstreamStatus;
        const retained_capacity = self.buffered_body.capacity;
        const body = try self.buffered_body.toOwnedSlice(self.allocator);
        self.buffered_body = .empty;
        errdefer self.allocator.free(body);
        if (self.metrics) |metrics| {
            metrics.t_first_byte_ns = sys.monotonicNs();
            metrics.usage = records.parseUsage(body, self.prepared.?.upstream_protocol);
            records.captureRawUsage(metrics.allocator, body, self.prepared.?.upstream_protocol, &metrics.raw_usage);
            // A token counter the backend cannot store (negative, fractional
            // or above maxInt(i64)) cannot be priced; report the captured
            // usage as overflow so the backend never receives or prices it.
            if (metrics.usage.overflowed) metrics.raw_usage.overflow(metrics.allocator);
            metrics.response_body_bytes = body.len;
            // The gateway publishes usage without prices; the backend snapshots
            // pricing and computes cost when it persists the event.
        }
        // Move the captured session-id borrow into the event; on an emit error
        // the borrow stays valid (the slot is not recycled), so nothing is
        // freed here.
        const session_id = self.session_id_header;
        self.session_id_header = null;
        self.emitEvent(.{ .buffered = .{
            .status = self.status,
            .content_type = self.content_type,
            .body = body,
            .session_id = session_id,
        } }, self.takeMetrics()) catch |err| {
            if (self.engine) |engine| engine.buffered_response_bytes -= retained_capacity;
            return err;
        };
        if (self.engine) |engine| engine.buffered_response_bytes -= retained_capacity;
    }

    pub fn emitFailure(self: *UpstreamTransfer, reason: messages.FailureReason) void {
        if (self.metrics) |metrics| metrics.outcome = if (reason == .timeout) .upstream_timeout else .upstream_failure;
        self.emitEvent(.{ .failure = reason }, self.takeMetrics()) catch unreachable;
    }

    pub fn emitEnd(self: *UpstreamTransfer) !void {
        try self.emitEvent(.end, self.takeMetrics());
    }

    pub fn emitEvent(self: *UpstreamTransfer, event: messages.EventData, m_metrics: ?*records.RequestMetrics) !void {
        const engine = self.engine orelse return self.sink.emit(self.context.?, event, m_metrics);
        engine.sink_callback_depth += 1;
        defer engine.sink_callback_depth -= 1;
        try self.sink.emit(self.context.?, event, m_metrics);
    }

    fn takeMetrics(self: *UpstreamTransfer) ?*records.RequestMetrics {
        const metrics = self.metrics;
        self.metrics = null;
        return metrics;
    }

    pub fn reserveBufferedCapacity(self: *UpstreamTransfer, required: usize) !void {
        if (required <= self.buffered_body.capacity) return;
        const engine = self.engine orelse return self.buffered_body.ensureTotalCapacityPrecise(self.allocator, required);
        const added = required - self.buffered_body.capacity;
        if (added > engine.buffered_response_limit -| engine.buffered_response_bytes) return error.BufferedResponseBudgetExceeded;
        engine.buffered_response_bytes += added;
        self.buffered_body.ensureTotalCapacityPrecise(self.allocator, required) catch |err| {
            engine.buffered_response_bytes -= added;
            return err;
        };
    }

    pub fn releaseBufferedCapacity(self: *UpstreamTransfer) void {
        const engine = self.engine orelse return;
        std.debug.assert(engine.buffered_response_bytes >= self.buffered_body.capacity);
        engine.buffered_response_bytes -= self.buffered_body.capacity;
    }
};
