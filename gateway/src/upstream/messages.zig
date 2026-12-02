const std = @import("std");
const virtual_gateway = @import("kosmoy-gateway-runtime-state");
const records = @import("kosmoy-gateway-telemetry");
const RuntimeHandle = @import("kosmoy-gateway-runtime-state").RuntimeHandle;
const catalog = @import("kosmoy-gateway-catalog");
const OwnedBody = @import("owned_body.zig").OwnedBody;

// The single provider-construction wire-format key, re-exported for the
// provider path only (see `provider.types.WireFormat`). Downstream routing and
// upstream dispatch use the typed `ClientProtocol` / `UpstreamProtocol` below.
pub const WireFormat = catalog.WireFormat;
pub const ClientProtocol = catalog.ClientProtocol;
pub const UpstreamProtocol = catalog.UpstreamProtocol;
pub const validateCompatibility = catalog.validateCompatibility;
pub const upstreamProtocolOfClient = catalog.upstreamProtocolOfClient;
pub const ProviderCacheId = catalog.ProviderCacheId;
pub const ModelStatus = catalog.ModelStatus;
pub const ModelTarget = catalog.ModelTarget;
pub const McpTarget = catalog.McpTarget;
pub const CompiledUpstreamTarget = catalog.CompiledUpstreamTarget;

pub const initial_credit = 64 * 1024;
pub const max_chunk_bytes = 16 * 1024;
pub const max_inflight_chunks = initial_credit / max_chunk_bytes;
// Applied to streaming and non-streaming responses until per-route limits exist.
pub const max_response_bytes = 32 * 1024 * 1024;

// Bounded slot-owned capture for the upstream `mcp-session-id` response header.
// Same value as the request-side passthrough header bound
// (`max_passthrough_header_value_bytes`): a session id is forwarded as-is up to
// this many bytes; a longer upstream value fails the transfer rather than being
// truncated, because an opaque session id must never change. The capture is
// never heap-allocated; the response event borrows the slot buffer.
pub const max_mcp_session_id_bytes = 4096;

// Upper bound for one client header value the gateway forwards upstream (MCP
// `Accept`/`Content-Type`/`Mcp-Session-Id`/`MCP-Protocol-Version`/
// `Last-Event-ID`, Anthropic `anthropic-version`/`anthropic-beta`). A longer
// value is a local 400; see docs/reference/limits.md.
pub const max_passthrough_header_value_bytes = 4096;

// A forwarded client header value must be a valid HTTP field value: no control
// bytes other than horizontal tab and no DEL. The downstream parser already
// rejects CR, LF and NUL; this repeats the check at the point where the value
// becomes an upstream header line so no caller can bypass it.
pub fn validPassthroughValue(value: []const u8) bool {
    if (value.len > max_passthrough_header_value_bytes) return false;
    for (value) |byte| {
        if ((byte < 0x20 and byte != '\t') or byte == 0x7f) return false;
    }
    return true;
}

// The upstream HTTP method for a forwarded request. POST is the default for
// chat/messages; MCP also uses GET and DELETE (bodyless JSON-RPC).
pub const Method = enum { post, get, delete };

// The optional MCP client headers forwarded upstream; an absent header is "".
pub const McpHeaderValues = struct {
    accept: []const u8 = "",
    content_type: []const u8 = "",
    session_id: []const u8 = "",
    protocol_version: []const u8 = "",
    last_event_id: []const u8 = "",
};

// Owned per-request MCP routing metadata; built on the shard thread by
// `mcp.collectRouteMeta`, consumed by the MCP preparer on every outcome.
// `mcp_name` and the forwarded header values are views into the single owned
// `storage` allocation (one alloc + one free per request, laid out
// contiguously in declaration order); the struct is never a view into
// `ClientSession` storage, so it can cross the preparation boundary. It is
// freed exactly once: by the preparer, by `PreparationPool.submit`'s error
// paths, or by `deinitStart`.
pub const McpRouteMeta = struct {
    // The single owned allocation backing the views below.
    storage: []u8,
    mcp_name: []const u8,
    method: Method = .post,
    accept: []const u8 = &.{},
    content_type: []const u8 = &.{},
    session_id: []const u8 = &.{},
    protocol_version: []const u8 = &.{},
    last_event_id: []const u8 = &.{},

    // Build a meta from the server name and the forwarded header values into
    // one owned allocation. The name is expected to be non-empty (the route
    // guarantees it); callers validate before calling.
    pub fn init(allocator: std.mem.Allocator, mcp_name: []const u8, values: McpHeaderValues) !McpRouteMeta {
        const parts = [_][]const u8{ mcp_name, values.accept, values.content_type, values.session_id, values.protocol_version, values.last_event_id };
        var total: usize = 0;
        for (parts) |part| total += part.len;
        const storage = try allocator.alloc(u8, total);
        var views: [parts.len][]const u8 = undefined;
        var cursor: usize = 0;
        for (parts, &views) |part, *view| {
            @memcpy(storage[cursor .. cursor + part.len], part);
            view.* = storage[cursor .. cursor + part.len];
            cursor += part.len;
        }
        return .{
            .storage = storage,
            .mcp_name = views[0],
            .accept = views[1],
            .content_type = views[2],
            .session_id = views[3],
            .protocol_version = views[4],
            .last_event_id = views[5],
        };
    }

    pub fn deinit(self: McpRouteMeta, allocator: std.mem.Allocator) void {
        allocator.free(self.storage);
    }

    // Owned byte accounting for the queue budget: the single storage
    // allocation length, equal to the sum of the view lengths. Body bytes are
    // accounted separately by the caller.
    pub fn ownedBytes(self: McpRouteMeta) usize {
        return self.storage.len;
    }
};

// Owned per-request Anthropic passthrough headers copied from the client
// request head on the shard thread. The storage holds the complete upstream
// header lines (`anthropic-version: <value>` and `anthropic-beta: <value>`),
// each NUL-terminated, so the transport links them into its request header
// list without composing or allocating. An absent header is the empty line;
// when both are absent nothing is allocated.
pub const AnthropicHeaders = struct {
    storage: []u8 = &.{},
    version_line: [:0]const u8 = "",
    beta_line: [:0]const u8 = "",

    const version_prefix = "anthropic-version: ";
    const beta_prefix = "anthropic-beta: ";

    // `version` and `beta` are validated client values ("" when absent).
    pub fn init(allocator: std.mem.Allocator, version: []const u8, beta: []const u8) !AnthropicHeaders {
        const version_len = if (version.len > 0) version_prefix.len + version.len + 1 else 0;
        const beta_len = if (beta.len > 0) beta_prefix.len + beta.len + 1 else 0;
        if (version_len + beta_len == 0) return .{};
        const storage = try allocator.alloc(u8, version_len + beta_len);
        var headers: AnthropicHeaders = .{ .storage = storage };
        if (version_len > 0) headers.version_line = writeLine(storage[0..version_len], version_prefix, version);
        if (beta_len > 0) headers.beta_line = writeLine(storage[version_len..], beta_prefix, beta);
        return headers;
    }

    fn writeLine(out: []u8, prefix: []const u8, value: []const u8) [:0]const u8 {
        @memcpy(out[0..prefix.len], prefix);
        @memcpy(out[prefix.len .. prefix.len + value.len], value);
        out[prefix.len + value.len] = 0;
        return out[0 .. prefix.len + value.len :0];
    }

    pub fn present(self: AnthropicHeaders) bool {
        return self.storage.len > 0;
    }

    pub fn deinit(self: AnthropicHeaders, allocator: std.mem.Allocator) void {
        if (self.storage.len > 0) allocator.free(self.storage);
    }

    pub fn ownedBytes(self: AnthropicHeaders) usize {
        return self.storage.len;
    }
};

// Owned per-request values copied from the client request head on the shard
// thread and consumed by the preparer on every outcome: the MCP routing
// metadata, or the Anthropic passthrough headers. OpenAI chat requests carry
// none. Freed exactly once, like the request body it travels with.
pub const RouteMeta = union(enum) {
    mcp: McpRouteMeta,
    anthropic: AnthropicHeaders,

    pub fn deinit(self: RouteMeta, allocator: std.mem.Allocator) void {
        switch (self) {
            .mcp => |meta| meta.deinit(allocator),
            .anthropic => |headers| headers.deinit(allocator),
        }
    }

    pub fn ownedBytes(self: RouteMeta) usize {
        return switch (self) {
            .mcp => |meta| meta.ownedBytes(),
            .anthropic => |headers| headers.ownedBytes(),
        };
    }
};

// The typed upstream work of one prepared request. The transport switches on
// the tag exactly once per configuration concern (URL, method, header path,
// cache key, streaming); the destructor switches exactly once. Beyond the
// common `PreparedRequest.body`, the model variant owns its optional
// Anthropic passthrough header storage and at most its remote's probe
// reservation; the MCP variant owns the single `header_storage` allocation.
pub const PreparedOperation = union(enum) {
    model: PreparedModelOperation,
    mcp: PreparedMcpOperation,

    pub fn isMcp(self: PreparedOperation) bool {
        return switch (self) {
            .model => false,
            .mcp => true,
        };
    }

    pub fn url(self: PreparedOperation) [:0]const u8 {
        return switch (self) {
            .model => |operation| operation.target.url,
            .mcp => |operation| operation.target.url,
        };
    }

    pub fn authHeaderLine(self: PreparedOperation) [:0]const u8 {
        return switch (self) {
            .model => |operation| operation.target.auth_header_line,
            .mcp => |operation| operation.target.auth_header_line,
        };
    }

    // The optional fixed extra header line is a model-only concept (e.g.
    // `anthropic-version: 2023-06-01`); MCP targets never carry one.
    pub fn extraHeaderLine(self: PreparedOperation) [:0]const u8 {
        return switch (self) {
            .model => |operation| operation.target.extra_header_line,
            .mcp => "",
        };
    }

    pub fn cacheKey(self: PreparedOperation) ProviderCacheId {
        return switch (self) {
            .model => |operation| operation.cache_key,
            .mcp => |operation| operation.cache_key,
        };
    }

    pub fn streaming(self: PreparedOperation) bool {
        return switch (self) {
            .model => |operation| operation.streaming,
            .mcp => |operation| operation.streaming,
        };
    }

    pub fn upstreamProtocol(self: PreparedOperation) UpstreamProtocol {
        return switch (self) {
            .model => |operation| operation.target.upstream_protocol,
            .mcp => |operation| operation.target.upstream_protocol,
        };
    }

    // MCP-only accessors. The model variant has no MCP optionals, so these
    // return the empty view / empty slice.
    pub fn accept(self: PreparedOperation) []const u8 {
        return switch (self) {
            .model => "",
            .mcp => |operation| operation.accept,
        };
    }

    pub fn contentType(self: PreparedOperation) []const u8 {
        return switch (self) {
            .model => "",
            .mcp => |operation| operation.content_type,
        };
    }

    pub fn sessionId(self: PreparedOperation) []const u8 {
        return switch (self) {
            .model => "",
            .mcp => |operation| operation.session_id,
        };
    }

    pub fn mcpServerName(self: PreparedOperation) []const u8 {
        return switch (self) {
            .model => "",
            .mcp => |operation| operation.target.mcp_server_name,
        };
    }

    // The upstream HTTP method. Model targets are always POST; MCP targets use
    // the per-request method (POST/GET/DELETE).
    pub fn method(self: PreparedOperation) Method {
        return switch (self) {
            .model => .post,
            .mcp => |operation| operation.method,
        };
    }

    // The telemetry attribution of the resolved asset: model or MCP. Borrowed
    // from the retained catalog generation, never owned.
    pub fn attribution(self: PreparedOperation) records.TelemetryAttribution {
        return switch (self) {
            .model => |operation| .{ .model = .{
                .model_name = operation.target.model_name,
                .provider_account_id = operation.target.provider_account_id,
                .model_remote_id = operation.target.remote_id,
                .provider_kind = operation.target.provider_kind,
                .api_surface = operation.target.api_surface,
                .usage_dialect = operation.target.usage_dialect,
                .pricing_calculator = operation.target.pricing_calculator,
            } },
            .mcp => |operation| .{ .mcp = .{
                .mcp_server_name = operation.target.mcp_server_name,
            } },
        };
    }

    // Free the operation's owned storage. Switches exactly once; the model
    // variant releases a still-held probe reservation and its Anthropic
    // passthrough header storage (the body is freed by `PreparedRequest.deinit`).
    pub fn deinit(self: PreparedOperation, allocator: std.mem.Allocator) void {
        switch (self) {
            .model => |operation| {
                var owned = operation;
                owned.releaseProbe();
                owned.anthropic_headers.deinit(allocator);
            },
            .mcp => |operation| {
                if (operation.header_storage.len > 0) allocator.free(operation.header_storage);
            },
        }
    }
};

// A model upstream operation: the compiled target, the per-request cache key
// (generation stamp + provider ordinal), the streaming flag and, for Anthropic
// Messages requests, the owned client passthrough headers. All target slices
// are borrowed from the catalog generation the `PreparedRequest`'s
// `runtime_handle` retains for the whole transfer.
pub const PreparedModelOperation = struct {
    target: ModelTarget,
    cache_key: ProviderCacheId,
    streaming: bool,
    // True while this request owns the remote's single probe reservation
    // (`RemoteSelection.holds_probe`). The transfer releases it after its
    // status update; every other disposal releases it in `deinit`.
    holds_probe: bool = false,
    anthropic_headers: AnthropicHeaders = .{},

    pub fn releaseProbe(self: *PreparedModelOperation) void {
        if (!self.holds_probe) return;
        self.holds_probe = false;
        if (self.target.status) |status| status.releaseProbe();
    }
};

// An MCP upstream operation: the compiled target, the per-request method, the
// streaming flag, and the owned MCP passthrough header views. The views
// (`accept` / `content_type` / `session_id` / `protocol_version` /
// `last_event_id`) point into the single owned `header_storage` allocation,
// moved from `McpRouteMeta` by the MCP preparer;
// `deinit` frees exactly that one allocation. For chat/messages the whole MCP
// shape simply does not exist (the `.model` variant is used), so model records
// never carry MCP optionals.
pub const PreparedMcpOperation = struct {
    target: McpTarget,
    cache_key: ProviderCacheId,
    method: Method = .post,
    streaming: bool,
    header_storage: []u8 = &.{},
    accept: []const u8 = &.{},
    content_type: []const u8 = &.{},
    session_id: []const u8 = &.{},
    protocol_version: []const u8 = &.{},
    last_event_id: []const u8 = &.{},
};

pub const PreparedRequest = struct {
    // The owned request body, moved in by the preparer and freed by `deinit`.
    // Once `begin` stores this value in a transfer, the transfer is the sole
    // owner; callers must pass `already_consumed` on transport rollback.
    body: OwnedBody,
    // Retains the catalog generation which owns the operation's borrowed
    // target slices (URL/auth/model or MCP attribution) for the whole transfer.
    // It is never duplicated: the transfer and the telemetry record each clone
    // it exactly once.
    runtime_handle: RuntimeHandle = .{},
    // Best-effort per-request telemetry record. Created by the worker before
    // preparation; ownership moves to the transfer and then to the terminal
    // completion carried by `scheduler.Completion.metrics`.
    metrics: ?*records.RequestMetrics = null,
    // The routed client protocol and the resolved upstream protocol, stamped at
    // preparation. The transfer asserts they are compatible at `begin`.
    client_protocol: ClientProtocol,
    upstream_protocol: UpstreamProtocol,
    operation: PreparedOperation,

    // Complete owned request payload retained between preparation and
    // transport, including the moved passthrough header allocation.
    pub fn ownedPayloadBytes(self: PreparedRequest) usize {
        return self.body.len() + switch (self.operation) {
            .model => |operation| operation.anthropic_headers.ownedBytes(),
            .mcp => |operation| operation.header_storage.len,
        };
    }

    pub fn deinit(self: PreparedRequest, allocator: std.mem.Allocator) void {
        self.body.deinit(allocator);
        self.operation.deinit(allocator);
        self.runtime_handle.deinit();
        if (self.metrics) |metrics| metrics.destroy();
    }
};

pub const RequestToken = struct {
    request_id: u64,
    // The id of the entity that prepared this request. For the large-body path
    // it is the preparation worker's id; for a fused inline request it is the
    // owning shard's id, which doubles as the inline-path marker. It never
    // identifies a transport owner, because the upstream transport lives on
    // the GatewayShard thread.
    preparer_id: u16,
};

// Request identity is split into two non-overlapping 63-bit domains. Directory
// tokens always keep the origin bit clear; inline and synthetic identities set
// it. Keeping the partition here makes every producer and consumer use the same
// rule instead of inferring origin from a preparer id or an out-of-range lookup.
pub const request_origin_bit = @as(u64, 1) << 63;
pub const max_request_origin_payload = request_origin_bit - 1;

pub fn isInlineRequestId(request_id: u64) bool {
    return request_id & request_origin_bit != 0;
}

pub fn makeInlineRequestId(payload: u64) !u64 {
    if (payload > max_request_origin_payload) return error.RequestIdExhausted;
    return request_origin_bit | payload;
}

pub fn makeDirectoryRequestId(payload: u64) !u64 {
    if (payload & request_origin_bit != 0) return error.InvalidDirectoryRequestId;
    return payload;
}

pub const RequestContext = struct {
    token: RequestToken,
    shard_id: u16,
    session_id: u64,
    keep_alive: bool,
    // The upstream protocol of the resolved target, stamped by the transport at
    // transfer start; it rides every completion/event so the shard can pick the
    // streaming usage parser without any provider state. The default covers
    // local responses that never reach the transport (no usage is ever parsed
    // for them). The routed client protocol lives on `ClientSession` and the
    // prepared request; it never rides events.
    upstream_protocol: UpstreamProtocol = .openai_chat,
};

pub const ContentType = enum {
    application_json,
    event_stream,
    octet_stream,

    pub fn value(self: ContentType) []const u8 {
        return switch (self) {
            .application_json => "application/json",
            .event_stream => "text/event-stream",
            .octet_stream => "application/octet-stream",
        };
    }
};

pub const ResponseHead = struct {
    status: u16,
    content_type: ContentType,
    chunked: bool,
    // Borrow of the transfer slot's `mcp-session-id` capture buffer when the
    // upstream sent one. The borrow is valid until the event is consumed on
    // the shard thread (the slot is only recycled after the terminal event is
    // consumed); `upstream/client.zig` copies it into the downstream head.
    // Chat/messages responses never set it. NOT owned — `deinitEvent` must
    // not free it.
    session_id: ?[]const u8 = null,
};

pub const BufferedResponse = struct {
    status: u16,
    content_type: ContentType,
    body: []u8,
    session_id: ?[]const u8 = null,
};

// Why an upstream transfer failed. `timeout` means the absolute upstream
// deadline (`CURLOPT_TIMEOUT_MS`) or the connect timeout fired; the shard maps
// a pre-head timeout to a 504 semantic failure. Every other curl failure is
// `other` and keeps the generic 502 behavior.
pub const FailureReason = enum {
    timeout,
    other,
};

pub const EventData = union(enum) {
    buffered: BufferedResponse,
    response_head: ResponseHead,
    data: []u8,
    end,
    failure: FailureReason,
};

pub fn deinitEvent(data: EventData, allocator: std.mem.Allocator) void {
    switch (data) {
        .buffered => |response| allocator.free(response.body),
        .response_head => {},
        .data => |bytes| allocator.free(bytes),
        else => {},
    }
}

test "request identity helpers preserve the origin partition" {
    try std.testing.expect(!isInlineRequestId(try makeDirectoryRequestId(max_request_origin_payload)));
    try std.testing.expect(isInlineRequestId(try makeInlineRequestId(0)));
    try std.testing.expect(isInlineRequestId(try makeInlineRequestId(max_request_origin_payload)));
    try std.testing.expectError(error.InvalidDirectoryRequestId, makeDirectoryRequestId(request_origin_bit));
    try std.testing.expectError(error.RequestIdExhausted, makeInlineRequestId(request_origin_bit));
}

test "prepared operation switches exactly once and frees only the mcp storage" {
    const allocator = std.testing.allocator;
    // Model operation: the destructor owns nothing beyond the common body.
    var model = PreparedOperation{ .model = .{
        .target = .{
            .url = "http://127.0.0.1/v1",
            .auth_header_line = "authorization: test",
            .extra_header_line = "anthropic-version: 2023-06-01",
            .upstream_protocol = .anthropic_messages,
            .provider_ordinal = 0,
            .model_name = "claude",
            .provider_account_id = "provider",
        },
        .cache_key = .{ .generation_id = 1, .provider_ordinal = 0 },
        .streaming = false,
    } };
    try std.testing.expect(!model.isMcp());
    try std.testing.expectEqualStrings("http://127.0.0.1/v1", model.url());
    try std.testing.expectEqualStrings("anthropic-version: 2023-06-01", model.extraHeaderLine());
    try std.testing.expectEqual(Method.post, model.method());
    try std.testing.expectEqual(UpstreamProtocol.anthropic_messages, model.upstreamProtocol());
    model.deinit(allocator);

    // MCP operation: the destructor frees the single owned header storage.
    const header_storage = try allocator.alloc(u8, 8);
    var mcp_op = PreparedOperation{ .mcp = .{
        .target = .{
            .url = "http://127.0.0.1/mcp",
            .auth_header_line = "authorization: Bearer mcp-key",
            .catalog_ordinal = 1,
            .mcp_server_name = "tools-server",
        },
        .cache_key = .{ .generation_id = 1, .provider_ordinal = 1 },
        .method = .get,
        .streaming = false,
        .header_storage = header_storage,
        .accept = "",
        .content_type = "",
        .session_id = "",
    } };
    try std.testing.expect(mcp_op.isMcp());
    try std.testing.expectEqual(Method.get, mcp_op.method());
    try std.testing.expectEqualStrings("", mcp_op.extraHeaderLine());
    mcp_op.deinit(allocator); // frees header_storage exactly once

    // The model variant never carries MCP optionals.
    try std.testing.expect(!@hasField(PreparedModelOperation, "header_storage"));
    try std.testing.expect(!@hasField(PreparedModelOperation, "session_id"));
}

test "prepared operation attribution is typed per asset" {
    var model = PreparedOperation{ .model = .{
        .target = .{
            .url = "http://127.0.0.1/v1",
            .auth_header_line = "authorization: test",
            .upstream_protocol = .openai_chat,
            .provider_ordinal = 0,
            .model_name = "gpt-4o",
            .provider_account_id = "openai_shared",
        },
        .cache_key = .{ .generation_id = 1 },
        .streaming = false,
    } };
    const model_attribution = model.attribution();
    try std.testing.expectEqualStrings("gpt-4o", switch (model_attribution) {
        .model => |a| a.model_name,
        else => "",
    });
    try std.testing.expectEqualStrings("openai_shared", switch (model_attribution) {
        .model => |a| a.provider_account_id,
        else => "",
    });
    model.deinit(std.testing.allocator);

    var mcp_op = PreparedOperation{ .mcp = .{
        .target = .{
            .url = "http://127.0.0.1/mcp",
            .auth_header_line = "",
            .catalog_ordinal = 0,
            .mcp_server_name = "tools-server",
        },
        .cache_key = .{ .generation_id = 1 },
        .streaming = false,
    } };
    const mcp_attribution = mcp_op.attribution();
    try std.testing.expectEqualStrings("tools-server", switch (mcp_attribution) {
        .mcp => |a| a.mcp_server_name,
        else => "",
    });
    // MCP attribution is never a model attribution.
    try std.testing.expect(!(switch (mcp_attribution) {
        .model => true,
        else => false,
    }));
    mcp_op.deinit(std.testing.allocator);
}

test "prepared request destructor frees body, mcp storage, handle and metrics exactly once" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            records.initProcessIdentity();
            const body = try allocator.dupe(u8, "{}");
            var owns_body = true;
            errdefer if (owns_body) allocator.free(body);
            const header_storage = try allocator.alloc(u8, 4);
            var owns_storage = true;
            errdefer if (owns_storage) allocator.free(header_storage);
            const metrics = try records.RequestMetrics.create(allocator, 1, "gateway");
            var owns_metrics = true;
            errdefer if (owns_metrics) metrics.destroy();
            var prepared = PreparedRequest{
                .body = .fromAllocation(body),
                .metrics = metrics,
                .client_protocol = .mcp_jsonrpc,
                .upstream_protocol = .mcp_streamable_http,
                .operation = .{ .mcp = .{
                    .target = .{
                        .url = "http://127.0.0.1/mcp",
                        .auth_header_line = "",
                        .catalog_ordinal = 0,
                        .mcp_server_name = "tools",
                    },
                    .cache_key = .{ .generation_id = 1 },
                    .streaming = false,
                    .header_storage = header_storage,
                } },
            };
            prepared.deinit(allocator);
            owns_body = false;
            owns_storage = false;
            owns_metrics = false;
        }
    }.run, .{});
}

test "prepared model request destructor releases only an owned probe reservation" {
    for ([_]bool{ false, true }) |owner| {
        var remote_status: ModelStatus = .{};
        remote_status.probe_reserved.store(true, .release);
        const prepared = PreparedRequest{
            .body = .fromAllocation(try std.testing.allocator.dupe(u8, "{}")),
            .client_protocol = .openai_chat,
            .upstream_protocol = .openai_chat,
            .operation = .{ .model = .{
                .target = .{ .url = "http://127.0.0.1/v1", .auth_header_line = "authorization: test", .upstream_protocol = .openai_chat, .provider_ordinal = 0, .model_name = "model", .provider_account_id = "provider", .status = &remote_status },
                .cache_key = .{ .generation_id = 1 },
                .streaming = false,
                .holds_probe = owner,
            } },
        };
        prepared.deinit(std.testing.allocator);
        try std.testing.expectEqual(!owner, remote_status.probe_reserved.load(.acquire));
    }
}

test "prepared payload accounting includes MCP metadata" {
    const allocator = std.testing.allocator;
    const body = try allocator.alloc(u8, 7);
    const storage = try allocator.alloc(u8, 19);
    var prepared = PreparedRequest{
        .body = .fromAllocation(body),
        .client_protocol = .mcp_jsonrpc,
        .upstream_protocol = .mcp_streamable_http,
        .operation = .{ .mcp = .{
            .target = .{ .url = "http://127.0.0.1/mcp", .auth_header_line = "", .catalog_ordinal = 0, .mcp_server_name = "mcp" },
            .cache_key = .{ .generation_id = 1 },
            .streaming = false,
            .header_storage = storage,
        } },
    };
    try std.testing.expectEqual(@as(usize, 26), prepared.ownedPayloadBytes());
    prepared.deinit(allocator);
}

test "route metadata lays out owned passthrough values and frees them once" {
    const allocator = std.testing.allocator;
    const mcp_meta = try McpRouteMeta.init(allocator, "tools", .{ .accept = "text/event-stream", .session_id = "s-1", .protocol_version = "2025-06-18", .last_event_id = "e-9" });
    const mcp_route: RouteMeta = .{ .mcp = mcp_meta };
    try std.testing.expectEqualStrings("tools", mcp_meta.mcp_name);
    try std.testing.expectEqualStrings("text/event-stream", mcp_meta.accept);
    try std.testing.expectEqualStrings("", mcp_meta.content_type);
    try std.testing.expectEqualStrings("s-1", mcp_meta.session_id);
    try std.testing.expectEqualStrings("2025-06-18", mcp_meta.protocol_version);
    try std.testing.expectEqualStrings("e-9", mcp_meta.last_event_id);
    try std.testing.expectEqual(@as(usize, "tools".len + "text/event-stream".len + "s-1".len + "2025-06-18".len + "e-9".len), mcp_route.ownedBytes());
    mcp_route.deinit(allocator);

    const headers = try AnthropicHeaders.init(allocator, "2024-01-01", "");
    const anthropic_route: RouteMeta = .{ .anthropic = headers };
    try std.testing.expect(headers.present());
    try std.testing.expectEqualStrings("anthropic-version: 2024-01-01", headers.version_line);
    try std.testing.expectEqualStrings("", headers.beta_line);
    try std.testing.expectEqual(@as(usize, "anthropic-version: 2024-01-01".len + 1), anthropic_route.ownedBytes());
    anthropic_route.deinit(allocator);

    const absent = try AnthropicHeaders.init(allocator, "", "");
    try std.testing.expect(!absent.present());
    absent.deinit(allocator);
}

test "passthrough values reject control bytes and oversized values" {
    try std.testing.expect(validPassthroughValue("tools-2024-04-04,\tprompt-caching"));
    try std.testing.expect(!validPassthroughValue("a\rb"));
    try std.testing.expect(!validPassthroughValue("a\x00b"));
    try std.testing.expect(!validPassthroughValue("a\x7fb"));
    const long_value = [_]u8{'x'} ** (max_passthrough_header_value_bytes + 1);
    try std.testing.expect(!validPassthroughValue(&long_value));
    try std.testing.expect(validPassthroughValue(long_value[0..max_passthrough_header_value_bytes]));
}
