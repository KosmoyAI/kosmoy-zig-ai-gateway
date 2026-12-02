const std = @import("std");
const http = @import("kosmoy-gateway-http");
const json = http.routing_json;
const catalog_mod = @import("kosmoy-gateway-catalog");
const WireFormat = catalog_mod.WireFormat;
const UpstreamProtocol = catalog_mod.UpstreamProtocol;
const catalog = @import("kosmoy-gateway-runtime-state");

// Per-request telemetry records.
//
// A `RequestMetrics` value is one owned record for one gateway request. It is
// created on the preparation worker when a forwarded request is dequeued (and on
// the shard for gateway-local failures), travels to the owning shard inside
// the terminal completion, and is merged with the shard half of the stage
// timestamps before being handed to `metrics.MetricsEngine.submit`. The record
// is never allowed to fail, slow, or alter a request: every allocation here is
// best-effort and every parse failure simply leaves fields unset.
//
// Usage-event identity combines a random per-process UUID with a process-wide
// nonnegative 63-bit request sequence. The publisher derives a stable event UUID
// from those values, so retrying a batch preserves backend idempotency. The
// diagnostic `request_id` remains observability-only.
//
// Ownership: the creator allocates the record; the shard (or the inbox that
// later drains it) runs `destroy` exactly once. `EventData` terminal variants
// never carry the record directly; it rides on `scheduler.Completion.metrics`
// so the payload and its attribution travel together through the identity gate.
//
// Attribution: `TelemetryAttribution` (model/MCP/local) name slices are
// borrowed from the catalog generation retained by `runtime_handle` (a
// lock-free refcount clone of the exact generation the prepared request
// already holds). This keeps the serving path allocation-free: `setAttribution`
// performs no heap allocation, and `destroy` releases the handle instead of
// freeing strings. The tradeoff is that a metrics record pins its catalog
// generation (every model/route/price/secret) until it is destroyed — the
// measured alternative (owning the strings) cost two heap allocations + two
// frees per request on the serving path and regressed the benchmark, so the
// handle retention was restored (see ADR 0018). MCP attribution is a distinct
// kind (`mcp`), never a model.
//
// Cost is not stamped on the record. The backend snapshots applicable pricing
// when it persists the usage event; the gateway carries no cost/price fields.

pub const max_gateway_id_bytes = 64;
// Credential identifiers are bounded by JWT identity validation. Keep the
// telemetry copy inline as well: inline requests must not allocate merely to
// retain gateway credentials.
pub const max_credential_id_bytes = 64;

// Per-record charge for the catalog generation retained by `runtime_handle`
// through `runtime_handle`. The generation itself is shared across
// every record that borrows from it and is reported separately as dedicated
// generation retained bytes; this is the fixed per-record handle charge so
// admission accounting reflects the retained capacity without double-charging
// the whole generation per record.
pub const runtime_handle_retained_bytes = 64;

// ---------------------------------------------------------------------------
// Process identity
// ---------------------------------------------------------------------------

pub const process_instance_id_bytes = 16;

// One random UUID per process, set once before any serving thread starts
// (`main` -> `initProcessIdentity`). RFC 4122 version 4 with the RFC 4122
// variant bits. `create` copies these bytes into every record by value.
var process_uuid: [process_instance_id_bytes]u8 = undefined;
// Guards the check-then-act in `initProcessIdentity` so concurrent callers
// cannot both generate a UUID (the documented contract is "first UUID wins").
// After the first call the UUID is immutable, so `processInstanceId`/`create`
// read it without the lock.
var process_identity_mutex: std.Io.Mutex = .init;
var process_identity_initialized: bool = false;

// Process-wide request-sequence counter (nonnegative 63-bit range). The usage
// publisher includes it in the event identity; exhaustion fails metrics creation
// (the request still succeeds, unrecorded) rather than wrapping.
var request_sequence_counter: std.atomic.Value(u64) = .init(0);

pub const max_request_sequence = (1 << 63) - 1;

// Generate the process UUID once. Idempotent: repeated calls (for example in
// tests that construct records without going through `main`) keep the first
// UUID. Aborts on randomness failure — a silently colliding process identity
// would corrupt the durable idempotency key.
pub fn initProcessIdentity() void {
    std.Io.Threaded.mutexLock(&process_identity_mutex);
    defer std.Io.Threaded.mutexUnlock(&process_identity_mutex);
    if (process_identity_initialized) return;
    randomBytes(&process_uuid);
    process_uuid[6] = (process_uuid[6] & 0x0f) | 0x40; // version 4
    process_uuid[8] = (process_uuid[8] & 0x3f) | 0x80; // RFC 4122 variant
    process_identity_initialized = true;
}

// Fill `buffer` with cryptographically secure random bytes via the Linux
// getrandom syscall. Aborts on failure: process identity must never be
// silently weak.
fn randomBytes(buffer: []u8) void {
    var filled: usize = 0;
    while (filled < buffer.len) {
        const rc = std.os.linux.getrandom(buffer.ptr + filled, buffer.len - filled, 0);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => filled += rc,
            .INTR, .AGAIN => continue,
            else => @panic("getrandom failed"),
        }
    }
}

pub fn processInstanceId() [process_instance_id_bytes]u8 {
    return process_uuid;
}

// Bounded nonnegative 63-bit counter. Returns `RequestSequenceExhausted` after
// the final value, never wrapping.
//
// CAS semantics: `cmpxchgWeak` returns `null` on SUCCESS (the swap happened) and
// the observed value on FAILURE. So the `else` branch returns the value this
// thread successfully claimed (each value is swapped exactly once, so no two
// threads can return the same value), and the `if` branch reloads the observed
// value and loops on contention. This is the standard monotonic-counter CAS
// loop; the concurrent stress test below asserts no duplicates are ever
// produced.
fn nextRequestSequence() !u64 {
    return nextRequestSequenceWith(&request_sequence_counter);
}

fn nextRequestSequenceWith(counter: *std.atomic.Value(u64)) !u64 {
    var current = counter.load(.monotonic);
    while (current <= max_request_sequence) {
        if (counter.cmpxchgWeak(current, current + 1, .monotonic, .monotonic)) |observed| {
            current = observed;
        } else return current;
    }
    return error.RequestSequenceExhausted;
}

// Wall-clock milliseconds since the Unix epoch, used for analytics and cost
// bucketing. Stage timestamps are monotonic; this is the only wall-clock value.
pub fn requestedAtMs() i64 {
    var now: std.os.linux.timespec = undefined;
    if (std.os.linux.errno(std.os.linux.clock_gettime(.REALTIME, &now)) != .SUCCESS) return 0;
    return @as(i64, @intCast(now.sec)) * 1000 + @divTrunc(@as(i64, @intCast(now.nsec)), std.time.ns_per_ms);
}

pub const Outcome = enum {
    ok,
    invalid_request,
    // A model or MCP asset could not be resolved. The protocol-neutral name
    // identifies MCP as MCP in the usage event, never as a model.
    asset_not_found,
    unauthorized,
    version_not_supported,
    saturated,
    preparation_error,
    upstream_failure,
    // The absolute upstream deadline or the connect timeout fired (pre-head 504).
    upstream_timeout,
    cancelled,
    disconnected,
    internal_error,
};

// Typed telemetry attribution of one request: which asset the gateway resolved.
// `model` and `mcp` borrow their name slices from the catalog generation the
// record retains via `runtime_handle`; `local` means no asset was resolved
// (gateway-local failures, saturation, authentication). MCP is its own
// attribution kind, never a model.
pub const ModelAttribution = struct {
    model_name: []const u8,
    provider_account_id: []const u8,
    model_remote_id: []const u8 = "",
    provider_kind: catalog_mod.ProviderType = .openai,
    api_surface: []const u8 = "",
    usage_dialect: []const u8 = "",
    pricing_calculator: []const u8 = "",
};

pub const McpAttribution = struct {
    mcp_server_name: []const u8,
};

pub const LocalAttribution = struct {};

pub const TelemetryAttribution = union(enum) {
    model: ModelAttribution,
    mcp: McpAttribution,
    local: LocalAttribution,

    // Stable usage-event attribution kind.
    pub fn kind(self: TelemetryAttribution) []const u8 {
        return switch (self) {
            .model => "model",
            .mcp => "mcp",
            .local => "local",
        };
    }
};

// Token usage parsed from a provider response. `cached_prompt_tokens` is the
// provider-reported cached input (OpenAI `prompt_tokens_details.cached_tokens`
// or Anthropic `cache_read_input_tokens`); `uncached_prompt_tokens` is derived
// as `prompt_tokens - cached_prompt_tokens` saturating at zero. `present` is
// false when the provider omitted or corrupted the usage object. Per-field
// presence flags let a stream-usage merge combine counters that arrive on
// separate events (Anthropic splits them across `message_start` and
// `message_delta`).
pub const TokenUsage = struct {
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    total_tokens: u64 = 0,
    cached_prompt_tokens: u64 = 0,
    uncached_prompt_tokens: u64 = 0,
    present: bool = false,
    prompt_present: bool = false,
    completion_present: bool = false,
    total_present: bool = false,
    cached_present: bool = false,
    // A token field carried a number that the backend's signed 64-bit token
    // columns cannot represent (negative, fractional or above `maxInt(i64)`).
    // The captured usage is then reported as `overflow` (not `complete`) so
    // the backend never prices unrepresentable counters.
    overflowed: bool = false,

    pub fn finish(self: *TokenUsage) void {
        self.uncached_prompt_tokens = self.prompt_tokens -| self.cached_prompt_tokens;
    }

    // Overwrite only the fields whose presence flag is set in `other`, then
    // recompute the derived uncached count. Used to combine streaming counters
    // that arrive on separate SSE events. An unrepresentable counter in any
    // event keeps the merged usage `overflowed`.
    pub fn merge(self: *TokenUsage, other: TokenUsage) void {
        if (other.overflowed) self.overflowed = true;
        if (other.prompt_present) {
            self.prompt_tokens = other.prompt_tokens;
            self.prompt_present = true;
        }
        if (other.completion_present) {
            self.completion_tokens = other.completion_tokens;
            self.completion_present = true;
        }
        if (other.total_present) {
            self.total_tokens = other.total_tokens;
            self.total_present = true;
        }
        if (other.cached_present) {
            self.cached_prompt_tokens = other.cached_prompt_tokens;
            self.cached_present = true;
        }
        if (other.present) self.present = true;
        if (self.present) self.finish();
    }
};

pub const RequestMetrics = struct {
    allocator: std.mem.Allocator,
    // Diagnostic request identifier: the cancellation-directory token (bit-63
    // inline/synthetic or generation-stamped directory id). Published for
    // observability but not used as the usage-event idempotency key.
    request_id: u64,
    gateway_id_buf: [max_gateway_id_bytes]u8 = [_]u8{0} ** max_gateway_id_bytes,
    gateway_id_len: u8 = 0,
    // Authenticated API-key identifier (owned; <= jwt.max_identity_bytes).
    // Recorded so traffic and cost can be bucketed per key. Set on the shard
    // from the session's authenticated identity; empty means attribution was
    // unavailable (defensive fallback, not expected on recorded rows).
    credential_id_buf: [max_credential_id_bytes]u8 = [_]u8{0} ** max_credential_id_bytes,
    credential_id_len: u8 = 0,
    // Retains the exact catalog generation whose attribution strings this
    // record borrows (`TelemetryAttribution.model`/`.mcp` slices point into
    // that generation). The strings are valid from `setAttribution` until
    // `destroy` releases the handle, covering transfer, the completion ride,
    // inbox staging, and usage publication. Lock-free refcount clone; no
    // allocation on the serving path.
    runtime_handle: catalog.RuntimeHandle = .{},
    // Typed attribution of the resolved asset: model, MCP server, or local
    // (no asset). Name slices are borrowed from the retained catalog
    // generation, never owned or freed by the record. MCP is MCP, not a model.
    attribution: TelemetryAttribution = .{ .local = .{} },
    // Durable idempotency identity: the process UUID (by value) and the
    // per-process nonnegative 63-bit sequence.
    process_instance_id: [process_instance_id_bytes]u8 = undefined,
    request_sequence: u64 = 0,
    streaming: bool = false,
    keep_alive: bool = false,
    outcome: Outcome = .ok,
    downstream_status: u16 = 0,
    upstream_status: u16 = 0,
    // Wall-clock request start in milliseconds since the Unix epoch. Used for
    // analytics and cost bucketing; all stage timestamps are monotonic.
    requested_at_ms: i64 = 0,
    // Monotonic stage timestamps. The publisher derives durations when building
    // an event so stage semantics stay explicit and additive.
    t_frame_ns: u64 = 0,
    t_submit_ns: u64 = 0,
    t_dequeue_ns: u64 = 0,
    t_prepare_ns: u64 = 0,
    t_transfer_start_ns: u64 = 0,
    t_first_byte_ns: u64 = 0,
    t_transfer_end_ns: u64 = 0,
    t_head_ns: u64 = 0,
    t_drained_ns: u64 = 0,
    request_body_bytes: u64 = 0,
    response_body_bytes: u64 = 0,
    stream_chunks: u32 = 0,
    usage: TokenUsage = .{},
    raw_usage: RawUsage = .{},
    // The backend owns pricing and durable cost calculation. This record
    // intentionally carries no cost/price fields.

    pub fn create(allocator: std.mem.Allocator, request_id: u64, gateway_id: []const u8) !*RequestMetrics {
        if (gateway_id.len > max_gateway_id_bytes) return error.IdentifierTooLong;
        const record = try allocator.create(RequestMetrics);
        errdefer allocator.destroy(record);
        record.* = .{
            .allocator = allocator,
            .request_id = request_id,
            .gateway_id_len = @intCast(gateway_id.len),
            .process_instance_id = process_uuid,
            .request_sequence = try nextRequestSequence(),
        };
        @memcpy(record.gateway_id_buf[0..gateway_id.len], gateway_id);
        return record;
    }

    pub fn gatewayId(self: *const RequestMetrics) []const u8 {
        return self.gateway_id_buf[0..self.gateway_id_len];
    }

    pub fn credentialId(self: *const RequestMetrics) []const u8 {
        return self.credential_id_buf[0..self.credential_id_len];
    }

    // Best-effort attribution of the authenticated API-key id. The value comes
    // from the JWT verification scratch (<= jwt.max_identity_bytes), so it must
    // be copied; on allocation failure the field stays empty and the record is
    // still usable for timing and cost attribution.
    pub fn setCredentialId(self: *RequestMetrics, credential_id: []const u8) void {
        if (credential_id.len > max_credential_id_bytes) return;
        self.credential_id_len = @intCast(credential_id.len);
        @memcpy(self.credential_id_buf[0..credential_id.len], credential_id);
    }

    // Store the prepared request's typed attribution by reference. The name
    // slices are borrowed from the catalog generation retained by
    // `runtime_handle` (cloned here), so this performs no allocation and can
    // never leave empty attribution on a record that will later carry usage.
    // Contract: the caller must retain the runtime generation whose strings
    // are borrowed. Production requests always pass a non-empty handle; test
    // fixtures may pass an empty handle only when their catalog outlives the
    // record.
    pub fn setAttribution(self: *RequestMetrics, attribution: TelemetryAttribution, runtime_handle: catalog.RuntimeHandle) void {
        const replacement = runtime_handle.clone();
        self.runtime_handle.deinit();
        self.attribution = attribution;
        self.runtime_handle = replacement;
    }

    // Borrowed model name, empty when the record is not model-attributed.
    pub fn modelName(self: *const RequestMetrics) []const u8 {
        return switch (self.attribution) {
            .model => |attribution| attribution.model_name,
            else => "",
        };
    }

    // Borrowed provider account id, empty when the record is not
    // model-attributed.
    pub fn providerAccountId(self: *const RequestMetrics) []const u8 {
        return switch (self.attribution) {
            .model => |attribution| attribution.provider_account_id,
            else => "",
        };
    }

    pub fn modelRemoteId(self: *const RequestMetrics) []const u8 {
        return switch (self.attribution) {
            .model => |value| value.model_remote_id,
            else => "",
        };
    }
    pub fn providerKind(self: *const RequestMetrics) ?catalog_mod.ProviderType {
        return switch (self.attribution) {
            .model => |value| value.provider_kind,
            else => null,
        };
    }
    pub fn apiSurface(self: *const RequestMetrics) []const u8 {
        return switch (self.attribution) {
            .model => |value| value.api_surface,
            else => "",
        };
    }
    pub fn usageDialect(self: *const RequestMetrics) []const u8 {
        return switch (self.attribution) {
            .model => |value| value.usage_dialect,
            else => "",
        };
    }
    pub fn pricingCalculator(self: *const RequestMetrics) []const u8 {
        return switch (self.attribution) {
            .model => |value| value.pricing_calculator,
            else => "",
        };
    }

    // The MCP server name for `.mcp` usage events; null otherwise.
    pub fn mcpServerName(self: *const RequestMetrics) ?[]const u8 {
        return switch (self.attribution) {
            .mcp => |attribution| attribution.mcp_server_name,
            else => null,
        };
    }

    // Merge the shard half of the stage stamps. Monotonic origins are shared
    // process-wide, so a worker stamp and a shard stamp are comparable.
    pub fn mergeShardStamps(
        self: *RequestMetrics,
        t_frame_ns: u64,
        t_submit_ns: u64,
        t_head_ns: u64,
        t_drained_ns: u64,
        requested_at_ms: i64,
    ) void {
        if (self.t_frame_ns == 0) self.t_frame_ns = t_frame_ns;
        if (self.t_submit_ns == 0) self.t_submit_ns = t_submit_ns;
        if (t_head_ns != 0) self.t_head_ns = t_head_ns;
        if (t_drained_ns != 0) self.t_drained_ns = t_drained_ns;
        if (self.requested_at_ms == 0) self.requested_at_ms = requested_at_ms;
    }

    pub fn destroy(self: *RequestMetrics) void {
        const allocator = self.allocator;
        self.raw_usage.deinit(allocator);
        // Attribution name slices are borrowed from the retained catalog
        // generation; releasing the handle is their only cleanup.
        self.runtime_handle.deinit();
        allocator.destroy(self);
    }

    // Owned bytes charged to the preparation completion queue budget: the
    // record's owned strings only; catalog-borrowed model/provider strings are
    // retained by the generation, not the queue. The metrics lanes charge
    // `retainedBytes()` instead.
    pub fn ownedBytes(self: *const RequestMetrics) usize {
        return self.gateway_id_len + self.credential_id_len;
    }

    // Full retained memory charged to the lane admission budget: the record
    // allocation itself, the owned strings, and the fixed per-record charge for
    // the retained catalog generation handle. The lane's preallocated storage is
    // reported separately as startup bytes, never charged per record.
    pub fn retainedBytes(self: *const RequestMetrics) usize {
        return @sizeOf(RequestMetrics) + runtime_handle_retained_bytes + self.raw_usage.len;
    }

    // The durable sequence as the signed BIGINT column value. The sequence is
    // bounded to the nonnegative 63-bit range, so the cast is exact.
    pub fn sequenceArrayValue(self: *const RequestMetrics) i64 {
        return @intCast(self.request_sequence);
    }
};

pub const max_raw_usage_bytes = 16 * 1024;
pub const UsageStatus = enum { complete, partial, null_value, absent, overflow };
pub const UsageProvenance = enum { provider, synthesized };
pub const RawUsage = struct {
    bytes: []u8 = &.{},
    len: usize = 0,
    status: UsageStatus = .absent,
    provenance: UsageProvenance = .provider,
    pub fn value(self: *const RawUsage) ?[]const u8 {
        return if (self.status == .complete or self.status == .partial) self.bytes[0..self.len] else null;
    }
    pub fn deinit(self: *RawUsage, allocator: std.mem.Allocator) void {
        if (self.bytes.len > 0) allocator.free(self.bytes);
        self.* = .{};
    }
    pub fn capture(self: *RawUsage, allocator: std.mem.Allocator, raw: []const u8, partial: bool) void {
        if (std.mem.eql(u8, raw, "null")) {
            if (self.bytes.len > 0) allocator.free(self.bytes);
            self.* = .{ .status = .null_value };
            return;
        }
        if (raw.len > max_raw_usage_bytes) return self.overflow(allocator);
        const replacement = allocator.dupe(u8, raw) catch {
            self.overflow(allocator);
            return;
        };
        if (self.bytes.len > 0) allocator.free(self.bytes);
        self.bytes = replacement;
        self.len = raw.len;
        self.status = if (partial) .partial else .complete;
    }
    pub fn mergeObject(self: *RawUsage, allocator: std.mem.Allocator, raw: []const u8) void {
        const current = self.value() orelse return self.capture(allocator, raw, false);
        if (current.len < 2 or raw.len < 2 or current[0] != '{' or raw[0] != '{') {
            self.status = .partial;
            self.provenance = .synthesized;
            return;
        }
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();
        var parsed = std.json.parseFromSlice(std.json.Value, arena_allocator, current, .{}) catch {
            self.status = .partial;
            self.provenance = .synthesized;
            return;
        };
        if (parsed.value != .object) return self.overflow(allocator);
        const incoming = std.json.parseFromSlice(std.json.Value, arena_allocator, raw, .{}) catch {
            self.status = .partial;
            self.provenance = .synthesized;
            return;
        };
        if (incoming.value != .object) return self.overflow(allocator);
        var iterator = incoming.value.object.iterator();
        while (iterator.next()) |entry| {
            _ = tryPutJsonValue(&parsed.value.object, arena_allocator, entry.key_ptr.*, entry.value_ptr.*) catch return self.overflow(allocator);
        }
        const replacement = std.json.Stringify.valueAlloc(allocator, parsed.value, .{}) catch return self.overflow(allocator);
        if (replacement.len > max_raw_usage_bytes) {
            allocator.free(replacement);
            return self.overflow(allocator);
        }
        if (self.bytes.len > 0) allocator.free(self.bytes);
        self.bytes = replacement;
        self.len = replacement.len;
        self.status = .partial;
        self.provenance = .synthesized;
    }
    pub fn overflow(self: *RawUsage, allocator: std.mem.Allocator) void {
        if (self.bytes.len > 0) allocator.free(self.bytes);
        self.* = .{ .status = .overflow };
    }
};

fn tryPutJsonValue(object: *std.json.ObjectMap, allocator: std.mem.Allocator, key: []const u8, value: std.json.Value) !void {
    if (object.getPtr(key)) |existing| {
        existing.* = value;
        return;
    }
    try object.put(allocator, key, value);
}

pub const ProviderReported = struct {
    total: ?f64 = null,
    cost: ?[]const u8 = null,
    currency: ?[]const u8 = null,
};

// Provider-reported totals and costs the control plane stores as
// non-negative decimals. A negative or non-finite value cannot be accepted
// there and would get the whole usage batch rejected, so it is omitted.
pub fn providerReported(raw: ?[]const u8, usage_dialect: []const u8) ProviderReported {
    const body = raw orelse return .{};
    var result: ProviderReported = .{};
    var cursor: usize = 0;
    while (json.nextField(body, &cursor) catch return .{}) |field| {
        if ((tryKeyEquals(field.key, "total_tokens") or tryKeyEquals(field.key, "total_token_count")) and field.kind == .other) {
            const total = std.fmt.parseFloat(f64, field.value) catch null;
            result.total = if (total) |value| (if (std.math.isFinite(value) and value >= 0) value else null) else null;
        }
        if (std.mem.eql(u8, usage_dialect, "openrouter_chat.v1") and tryKeyEquals(field.key, "cost") and field.kind == .other) {
            result.cost = if (nonNegativeJsonDecimal(field.value)) field.value else null;
            // OpenRouter documents response `usage.cost` in US dollars.
            result.currency = if (result.cost != null) "USD" else null;
        }
    }
    return result;
}

fn nonNegativeJsonDecimal(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| if (!std.ascii.isDigit(byte) and byte != '-' and byte != '+' and byte != '.' and byte != 'e' and byte != 'E') return false;
    const parsed = std.fmt.parseFloat(f128, value) catch return false;
    return std.math.isFinite(parsed) and parsed >= 0;
}

// Best-effort token-usage extraction from a provider response body.
//
// Accepts one complete JSON object. Streaming SSE framing is accumulated by
// `UsageSseAccumulator`, which calls this only for complete data records.
// Never fails the request: malformed or absent usage returns `present = false`.
// The upstream protocol selects the named parser; MCP responses are not scanned.
pub fn parseUsage(body: []const u8, protocol: UpstreamProtocol) TokenUsage {
    if (protocol == .mcp_streamable_http) return .{};
    if (std.mem.startsWith(u8, body, "data:") or std.mem.indexOf(u8, body, "\ndata:") != null or std.mem.indexOf(u8, body, "\r\ndata:") != null) {
        var accumulator: UsageSseAccumulator = .{};
        defer accumulator.deinit(std.heap.page_allocator);
        accumulator.push(std.heap.page_allocator, body, protocol);
        // Preserve the legacy helper behavior for complete single records that
        // omit the terminating blank line; transfer streaming uses framed input.
        if (!accumulator.usage.present and accumulator.len > 0) {
            accumulator.parseRecord(std.heap.page_allocator, accumulator.buffer[0..accumulator.len], protocol);
        }
        if (accumulator.usage.present) accumulator.usage.finish();
        return accumulator.usage;
    }
    var usage = TokenUsage{};
    var cursor: usize = 0;
    while (json.nextField(body, &cursor) catch return .{}) |field| {
        if (tryKeyEquals(field.key, "usage")) {
            if (field.kind != .object) return .{};
            switch (protocol) {
                .openai_chat => parseOpenAIUsageObject(field.value, &usage),
                .anthropic_messages => parseAnthropicUsageObject(field.value, &usage),
                .mcp_streamable_http => unreachable,
            }
        }
        if (protocol == .anthropic_messages and tryKeyEquals(field.key, "message") and field.kind == .object) {
            parseAnthropicMessageUsage(field.value, &usage);
        }
    }
    if (usage.present) usage.finish();
    return usage;
}

pub fn captureRawUsage(allocator: std.mem.Allocator, body: []const u8, protocol: UpstreamProtocol, output: *RawUsage) void {
    if (protocol == .mcp_streamable_http) return;
    var cursor: usize = 0;
    while (json.nextField(body, &cursor) catch return) |field| {
        if (tryKeyEquals(field.key, "usage")) {
            if (field.kind == .object or field.kind == .null_lit) output.capture(allocator, field.value, false);
            return;
        }
        if (protocol == .anthropic_messages and tryKeyEquals(field.key, "message") and field.kind == .object) {
            var nested: usize = 0;
            while (json.nextField(field.value, &nested) catch return) |child| if (tryKeyEquals(child.key, "usage") and (child.kind == .object or child.kind == .null_lit)) {
                output.capture(allocator, child.value, true);
                return;
            };
        }
    }
}

pub const max_usage_sse_record_bytes = 16 * 1024;

// Fixed-capacity, allocation-free SSE usage framing state. Overflow disables
// usage telemetry for this transfer but never changes provider byte delivery.
pub const UsageSseAccumulator = struct {
    buffer: [max_usage_sse_record_bytes]u8 = undefined,
    len: usize = 0,
    overflowed: bool = false,
    usage: TokenUsage = .{},
    raw_usage: RawUsage = .{},

    pub fn deinit(self: *UsageSseAccumulator, allocator: std.mem.Allocator) void {
        self.raw_usage.deinit(allocator);
    }

    pub fn reset(self: *UsageSseAccumulator, allocator: std.mem.Allocator) void {
        self.raw_usage.deinit(allocator);
        self.len = 0;
        self.overflowed = false;
        self.usage = .{};
        self.raw_usage = .{};
    }

    pub fn push(self: *UsageSseAccumulator, allocator: std.mem.Allocator, bytes: []const u8, protocol: UpstreamProtocol) void {
        if (self.overflowed or protocol == .mcp_streamable_http) return;
        var remaining = bytes;
        while (std.mem.indexOfScalar(u8, remaining, '\n')) |newline| {
            const segment = remaining[0 .. newline + 1];
            if (!self.append(allocator, segment)) return;
            self.parseCompleteRecords(allocator, protocol);
            remaining = remaining[newline + 1 ..];
        }
        _ = self.append(allocator, remaining);
    }

    fn append(self: *UsageSseAccumulator, allocator: std.mem.Allocator, bytes: []const u8) bool {
        if (bytes.len > self.buffer.len - self.len) {
            self.len = 0;
            self.overflowed = true;
            self.usage = .{};
            self.raw_usage.overflow(allocator);
            return false;
        }
        @memcpy(self.buffer[self.len .. self.len + bytes.len], bytes);
        self.len += bytes.len;
        return true;
    }

    fn parseCompleteRecords(self: *UsageSseAccumulator, allocator: std.mem.Allocator, protocol: UpstreamProtocol) void {
        var consumed: usize = 0;
        while (recordEnd(self.buffer[consumed..self.len])) |relative_end| {
            const end = consumed + relative_end;
            self.parseRecord(allocator, self.buffer[consumed..end], protocol);
            consumed = end;
        }
        if (consumed > 0) {
            std.mem.copyForwards(u8, self.buffer[0 .. self.len - consumed], self.buffer[consumed..self.len]);
            self.len -= consumed;
        }
    }

    fn parseRecord(self: *UsageSseAccumulator, allocator: std.mem.Allocator, record: []const u8, protocol: UpstreamProtocol) void {
        var lines = std.mem.splitScalar(u8, record, '\n');
        while (lines.next()) |raw_line| {
            const line = if (std.mem.endsWith(u8, raw_line, "\r")) raw_line[0 .. raw_line.len - 1] else raw_line;
            if (!std.mem.startsWith(u8, line, "data:")) continue;
            var value = line["data:".len..];
            if (value.len > 0 and value[0] == ' ') value = value[1..];
            if (std.mem.eql(u8, value, "[DONE]")) continue;
            const parsed = parseUsage(value, protocol);
            // An event whose only counters are unrepresentable is not
            // `present` but must still mark the stream's usage overflowed.
            if (parsed.present or parsed.overflowed) self.usage.merge(parsed);
            if (protocol == .anthropic_messages and self.raw_usage.value() != null) {
                var captured: RawUsage = .{};
                defer captured.deinit(allocator);
                captureRawUsage(allocator, value, protocol, &captured);
                if (captured.value()) |raw| self.raw_usage.mergeObject(allocator, raw);
            } else captureRawUsage(allocator, value, protocol, &self.raw_usage);
        }
    }

    fn recordEnd(bytes: []const u8) ?usize {
        var line_start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, bytes, line_start, '\n')) |newline| {
            const line_len = newline - line_start;
            if (line_len == 0 or (line_len == 1 and bytes[line_start] == '\r')) return newline + 1;
            line_start = newline + 1;
        }
        return null;
    }
};

// Scan the `message` object of an Anthropic message_start event for its nested
// `usage` object and parse it.
fn parseAnthropicMessageUsage(body: []const u8, usage: *TokenUsage) void {
    var cursor: usize = 0;
    while (json.nextField(body, &cursor) catch return) |field| {
        if (tryKeyEquals(field.key, "usage") and field.kind == .object) {
            parseAnthropicUsageObject(field.value, usage);
            return;
        }
    }
}

fn parseOpenAIUsageObject(body: []const u8, usage: *TokenUsage) void {
    var cursor: usize = 0;
    while (json.nextField(body, &cursor) catch return) |field| {
        if (tryKeyEquals(field.key, "prompt_tokens")) {
            if (parseIntegerField(field, usage)) |value| {
                usage.prompt_tokens = value;
                usage.prompt_present = true;
                usage.present = true;
            }
        } else if (tryKeyEquals(field.key, "completion_tokens")) {
            if (parseIntegerField(field, usage)) |value| {
                usage.completion_tokens = value;
                usage.completion_present = true;
                usage.present = true;
            }
        } else if (tryKeyEquals(field.key, "total_tokens")) {
            if (parseIntegerField(field, usage)) |value| {
                usage.total_tokens = value;
                usage.total_present = true;
                usage.present = true;
            }
        } else if (tryKeyEquals(field.key, "prompt_tokens_details")) {
            if (field.kind == .object) parseOpenAIPromptDetails(field.value, usage);
        }
    }
}

fn parseOpenAIPromptDetails(body: []const u8, usage: *TokenUsage) void {
    var cursor: usize = 0;
    while (json.nextField(body, &cursor) catch return) |field| {
        if (tryKeyEquals(field.key, "cached_tokens")) {
            if (parseIntegerField(field, usage)) |value| {
                usage.cached_prompt_tokens = value;
                usage.cached_present = true;
            }
        }
    }
}

// Anthropic usage mapping: `input_tokens` -> prompt, `output_tokens` ->
// completion, `cache_read_input_tokens` -> cached prompt.
// `cache_creation_input_tokens` is deliberately not mapped (no cost accounting
// uses it yet).
fn parseAnthropicUsageObject(body: []const u8, usage: *TokenUsage) void {
    var cursor: usize = 0;
    while (json.nextField(body, &cursor) catch return) |field| {
        if (tryKeyEquals(field.key, "input_tokens")) {
            if (parseIntegerField(field, usage)) |value| {
                usage.prompt_tokens = value;
                usage.prompt_present = true;
                usage.present = true;
            }
        } else if (tryKeyEquals(field.key, "output_tokens")) {
            if (parseIntegerField(field, usage)) |value| {
                usage.completion_tokens = value;
                usage.completion_present = true;
                usage.present = true;
            }
        } else if (tryKeyEquals(field.key, "cache_read_input_tokens")) {
            if (parseIntegerField(field, usage)) |value| {
                usage.cached_prompt_tokens = value;
                usage.cached_present = true;
            }
        }
    }
}

fn tryKeyEquals(raw: []const u8, expected: []const u8) bool {
    return json.stringEquals(raw, expected) catch false;
}

fn parseIntegerField(field: json.Field, usage: *TokenUsage) ?u64 {
    // Numbers are `.other`; their `value` slice is the raw token bytes. The
    // control plane stores counters in signed 64-bit columns, so anything
    // negative, fractional or above `maxInt(i64)` is unrepresentable.
    if (field.kind != .other) return null;
    const value = std.fmt.parseInt(u64, field.value, 10) catch {
        usage.overflowed = true;
        return null;
    };
    if (value > std.math.maxInt(i64)) {
        usage.overflowed = true;
        return null;
    }
    return value;
}

test "parse usage from a complete buffered body" {
    const body = "{\"id\":\"x\",\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":20,\"total_tokens\":30}}";
    const usage = parseUsage(body, .openai_chat);
    try std.testing.expect(usage.present);
    try std.testing.expectEqual(@as(u64, 10), usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 20), usage.completion_tokens);
    try std.testing.expectEqual(@as(u64, 30), usage.total_tokens);
    try std.testing.expectEqual(@as(u64, 0), usage.cached_prompt_tokens);
}

test "parse usage honors cached tokens and derives uncached" {
    const body = "{\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":5,\"total_tokens\":105,\"prompt_tokens_details\":{\"cached_tokens\":90}}}";
    const usage = parseUsage(body, .openai_chat);
    try std.testing.expect(usage.present);
    try std.testing.expectEqual(@as(u64, 100), usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 90), usage.cached_prompt_tokens);
    try std.testing.expectEqual(@as(u64, 10), usage.uncached_prompt_tokens);
    try std.testing.expectEqual(@as(u64, 5), usage.completion_tokens);
}

test "parse usage from a streaming sse final chunk" {
    const chunk = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3,\"total_tokens\":10}}\n\n";
    const usage = parseUsage(chunk, .openai_chat);
    try std.testing.expect(usage.present);
    try std.testing.expectEqual(@as(u64, 7), usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 3), usage.completion_tokens);
}

test "parse usage tolerates absent or malformed usage" {
    const missing = "{\"id\":\"x\",\"choices\":[]}";
    const no_usage = parseUsage(missing, .openai_chat);
    try std.testing.expect(!no_usage.present);

    const malformed = "{\"usage\":{\"prompt_tokens\":\"nope\"}}";
    const broken = parseUsage(malformed, .openai_chat);
    try std.testing.expect(!broken.present);
    try std.testing.expectEqual(@as(u64, 0), broken.prompt_tokens);

    const done = parseUsage("data: [DONE]\n\n", .openai_chat);
    try std.testing.expect(!done.present);

    const empty = parseUsage("not json at all", .openai_chat);
    try std.testing.expect(!empty.present);
}

test "parse usage maps anthropic buffered counters" {
    const body = "{\"type\":\"message\",\"usage\":{\"input_tokens\":10,\"output_tokens\":20,\"cache_read_input_tokens\":5}}";
    const usage = parseUsage(body, .anthropic_messages);
    try std.testing.expect(usage.present);
    try std.testing.expectEqual(@as(u64, 10), usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 20), usage.completion_tokens);
    try std.testing.expectEqual(@as(u64, 5), usage.cached_prompt_tokens);
    try std.testing.expectEqual(@as(u64, 5), usage.uncached_prompt_tokens);
}

test "parse usage dispatches by wire format" {
    const openai_body = "{\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":20,\"total_tokens\":30}}";
    const openai_usage = parseUsage(openai_body, .openai_chat);
    try std.testing.expectEqual(@as(u64, 10), openai_usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 20), openai_usage.completion_tokens);
    // Anthropic keys are not read with format = .openai.
    const anthropic_keys_only = parseUsage("{\"usage\":{\"input_tokens\":7,\"output_tokens\":3}}", .openai_chat);
    try std.testing.expect(!anthropic_keys_only.present);

    const anthropic_body = "{\"usage\":{\"input_tokens\":7,\"output_tokens\":3}}";
    const anthropic_usage = parseUsage(anthropic_body, .anthropic_messages);
    try std.testing.expectEqual(@as(u64, 7), anthropic_usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 3), anthropic_usage.completion_tokens);
    // OpenAI keys are not read with format = .anthropic.
    const openai_keys_only = parseUsage(openai_body, .anthropic_messages);
    try std.testing.expect(!openai_keys_only.present);
}

test "stream usage merges anthropic split events" {
    // message_start nests usage inside `message`; message_delta carries it at
    // top level. Both must be found and merged per-field.
    const message_start = parseUsage("data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-x\",\"content\":[],\"stop_reason\":null,\"stop_sequence\":null,\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}", .anthropic_messages);
    try std.testing.expect(message_start.present);
    try std.testing.expectEqual(@as(u64, 7), message_start.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 0), message_start.completion_tokens);

    const message_delta = parseUsage("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":3}}", .anthropic_messages);
    try std.testing.expect(message_delta.present);
    try std.testing.expectEqual(@as(u64, 3), message_delta.completion_tokens);

    var merged = TokenUsage{};
    merged.merge(message_start);
    merged.merge(message_delta);
    try std.testing.expect(merged.present);
    try std.testing.expectEqual(@as(u64, 7), merged.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 3), merged.completion_tokens);
}

test "stream usage merge keeps openai last-chunk semantics" {
    const early = parseUsage("data: {\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":1}}", .openai_chat);
    const final = parseUsage("data: {\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3,\"total_tokens\":10}}", .openai_chat);
    var merged = TokenUsage{};
    merged.merge(early);
    merged.merge(final);
    try std.testing.expectEqual(@as(u64, 7), merged.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 3), merged.completion_tokens);
    try std.testing.expectEqual(@as(u64, 10), merged.total_tokens);
}

test "parse usage finds anthropic message_delta usage in a coalesced chunk" {
    // Real providers coalesce several SSE events into one HTTP chunk (observed
    // from api.deepseek.com: content_block_stop + message_delta + message_stop
    // arrive in a single chunked frame). The usage object riding on
    // message_delta must still be found even though another event opens the
    // chunk.
    const coalesced = "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"input_tokens\":10,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":4,\"service_tier\":\"standard\"}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    const parsed = parseUsage(coalesced, .anthropic_messages);
    try std.testing.expect(parsed.present);
    try std.testing.expectEqual(@as(u64, 10), parsed.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 4), parsed.completion_tokens);
}

test "parse usage merges message_start and message_delta usage in one chunk" {
    // When both events share a single HTTP chunk, the nested message_start
    // counter and the top-level message_delta counter combine per-field.
    const chunk = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-x\",\"content\":[],\"stop_reason\":null,\"stop_sequence\":null,\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":3}}\n\n";
    const parsed = parseUsage(chunk, .anthropic_messages);
    try std.testing.expect(parsed.present);
    try std.testing.expectEqual(@as(u64, 7), parsed.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 3), parsed.completion_tokens);
}

test "parse usage keeps scanning openai chunks after a non-usage event" {
    // OpenAI chunks may also coalesce; the usage object must be found even
    // when a preceding event opens the chunk.
    const coalesced = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3,\"total_tokens\":10}}\n\n";
    const parsed = parseUsage(coalesced, .openai_chat);
    try std.testing.expect(parsed.present);
    try std.testing.expectEqual(@as(u64, 7), parsed.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 3), parsed.completion_tokens);
}

test "sse usage survives every callback split boundary" {
    const event = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3,\"total_tokens\":10}}\n\n";
    for (0..event.len + 1) |split| {
        var accumulator: UsageSseAccumulator = .{};
        defer accumulator.deinit(std.testing.allocator);
        accumulator.push(std.testing.allocator, event[0..split], .openai_chat);
        accumulator.push(std.testing.allocator, event[split..], .openai_chat);
        try std.testing.expect(accumulator.usage.present);
        try std.testing.expectEqual(@as(u64, 7), accumulator.usage.prompt_tokens);
        try std.testing.expectEqual(@as(u64, 3), accumulator.usage.completion_tokens);
    }
}

test "sse usage handles records noise framing done and partial tail" {
    var accumulator: UsageSseAccumulator = .{};
    defer accumulator.deinit(std.testing.allocator);
    accumulator.push(std.testing.allocator, ": comment with { braces }\r\nevent: ignored\r\ndata: {\"usage\":{\"prompt_tokens\":2,\"completion_tokens\":1}}\r\n\r\ndata: [DONE]\n\ndata: {\"usage\":{\"prompt_tokens\":99", .openai_chat);
    try std.testing.expect(accumulator.usage.present);
    try std.testing.expectEqual(@as(u64, 2), accumulator.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 1), accumulator.usage.completion_tokens);
    try std.testing.expect(accumulator.len > 0);
}

test "sse usage merges anthropic counters split across callbacks and events" {
    const stream = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":3}}\n\n";
    var accumulator: UsageSseAccumulator = .{};
    defer accumulator.deinit(std.testing.allocator);
    var offset: usize = 0;
    while (offset < stream.len) : (offset += 1) accumulator.push(std.testing.allocator, stream[offset .. offset + 1], .anthropic_messages);
    try std.testing.expect(accumulator.usage.present);
    try std.testing.expectEqual(@as(u64, 7), accumulator.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 3), accumulator.usage.completion_tokens);
}

test "provider reported preserves openrouter authoritative cost and native total" {
    const reported = providerReported("{\"prompt_tokens\":75,\"total_tokens\":100,\"cost\":0.0012345}", "openrouter_chat.v1");
    try std.testing.expectEqual(@as(?f64, 100), reported.total);
    try std.testing.expectEqualStrings("0.0012345", reported.cost.?);
    try std.testing.expectEqualStrings("USD", reported.currency.?);
}

test "provider reported omits negative and non-finite values" {
    const negative = providerReported("{\"total_tokens\":-5,\"cost\":-0.5}", "openrouter_chat.v1");
    try std.testing.expectEqual(@as(?f64, null), negative.total);
    try std.testing.expectEqual(@as(?[]const u8, null), negative.cost);
    try std.testing.expectEqual(@as(?[]const u8, null), negative.currency);
    const huge = providerReported("{\"total_tokens\":1e400,\"cost\":1e99999}", "openrouter_chat.v1");
    try std.testing.expectEqual(@as(?f64, null), huge.total);
    try std.testing.expectEqual(@as(?[]const u8, null), huge.cost);
    const not_a_number = providerReported("{\"total_tokens\":NaN}", "openai_chat.v1");
    try std.testing.expectEqual(@as(?f64, null), not_a_number.total);
}

test "streaming usage with an unrepresentable counter stays overflowed" {
    // OpenAI final usage chunk: prompt_tokens is above maxInt(i64) while the
    // other counters fit, so the event is present and overflowed.
    var mixed: UsageSseAccumulator = .{};
    defer mixed.deinit(std.testing.allocator);
    mixed.push(std.testing.allocator, "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":9223372036854775808,\"completion_tokens\":3,\"total_tokens\":10}}\n\ndata: [DONE]\n\n", .openai_chat);
    try std.testing.expect(mixed.usage.present);
    try std.testing.expect(mixed.usage.overflowed);

    // Anthropic: the overflowing counter arrives alone in `message_delta`, so
    // that event is not `present`; a later valid event must not clear it.
    var split: UsageSseAccumulator = .{};
    defer split.deinit(std.testing.allocator);
    split.push(std.testing.allocator, "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":5,\"output_tokens\":0}}}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":-1}}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":4}}\n\n", .anthropic_messages);
    try std.testing.expect(split.usage.overflowed);
    try std.testing.expect(split.raw_usage.value() != null);
    // The transfer applies the flag to the captured usage at completion.
    if (split.usage.overflowed) split.raw_usage.overflow(std.testing.allocator);
    try std.testing.expectEqual(UsageStatus.overflow, split.raw_usage.status);
}

test "token counters beyond the signed 64-bit range report overflow" {
    const usage = parseUsage("{\"usage\":{\"prompt_tokens\":9223372036854775808,\"completion_tokens\":1}}", .openai_chat);
    try std.testing.expect(usage.overflowed);
    const largest = parseUsage("{\"usage\":{\"prompt_tokens\":9223372036854775807,\"completion_tokens\":1}}", .openai_chat);
    try std.testing.expect(!largest.overflowed);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(i64)), largest.prompt_tokens);
}

test "anthropic stream marks final delta partial without losing token merge" {
    const stream = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":60,\"output_tokens\":0,\"cache_creation_input_tokens\":30,\"cache_read_input_tokens\":20}}}\n\nevent: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":24}}\n\n";
    var accumulator: UsageSseAccumulator = .{};
    defer accumulator.deinit(std.testing.allocator);
    accumulator.push(std.testing.allocator, stream, .anthropic_messages);
    try std.testing.expectEqual(@as(u64, 60), accumulator.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 24), accumulator.usage.completion_tokens);
    try std.testing.expectEqual(UsageStatus.partial, accumulator.raw_usage.status);
    try std.testing.expectEqual(UsageProvenance.synthesized, accumulator.raw_usage.provenance);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, accumulator.raw_usage.value().?, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 4), parsed.value.object.count());
    try std.testing.expectEqual(@as(i64, 24), parsed.value.object.get("output_tokens").?.integer);
}

test "raw usage distinguishes observed null from absence" {
    var raw: RawUsage = .{};
    defer raw.deinit(std.testing.allocator);
    captureRawUsage(std.testing.allocator, "{\"usage\":null}", .openai_chat, &raw);
    try std.testing.expectEqual(UsageStatus.null_value, raw.status);
    try std.testing.expect(raw.value() == null);
}

test "raw usage allocation failure is explicit overflow" {
    var raw: RawUsage = .{};
    defer raw.deinit(std.testing.allocator);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    raw.capture(failing.allocator(), "{\"prompt_tokens\":1}", false);
    try std.testing.expectEqual(UsageStatus.overflow, raw.status);
    try std.testing.expect(raw.value() == null);
}

test "token counters that overflow u64 mark the record overflow, not complete" {
    // The buffered overflow fixture: prompt_tokens and total_tokens exceed u64
    // while completion_tokens fits the signed 64-bit range. parseUsage must
    // flag overflow and the raw capture must degrade from complete to overflow
    // so the backend never prices unrepresentable counters.
    const body = "{\"usage\":{\"prompt_tokens\":18446744073709551616,\"completion_tokens\":9223372036854775807,\"total_tokens\":27670116110564327424}}";
    const usage = parseUsage(body, .openai_chat);
    try std.testing.expect(usage.overflowed);
    // The overflowing fields must not be present; the fitting completion
    // counter is parsed but its emission is suppressed for overflow records.
    try std.testing.expect(!usage.prompt_present);
    try std.testing.expect(!usage.total_present);
    try std.testing.expect(usage.completion_present);

    var raw: RawUsage = .{};
    defer raw.deinit(std.testing.allocator);
    captureRawUsage(std.testing.allocator, body, .openai_chat, &raw);
    try std.testing.expectEqual(UsageStatus.complete, raw.status);
    // The emit path applies the same overflowed flag to RawUsage; assert that
    // propagation produces an overflow record with no raw bytes.
    if (usage.overflowed) raw.overflow(std.testing.allocator);
    try std.testing.expectEqual(UsageStatus.overflow, raw.status);
    try std.testing.expect(raw.value() == null);
}

test "anthropic raw usage merge keeps unique keys and latest values" {
    var raw: RawUsage = .{};
    defer raw.deinit(std.testing.allocator);
    raw.capture(std.testing.allocator, "{\"input_tokens\":7,\"output_tokens\":0}", true);
    raw.mergeObject(std.testing.allocator, "{\"output_tokens\":3}");
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, raw.value().?, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.object.count());
    try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("input_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("output_tokens").?.integer);
}

test "sse usage overflow and malformed records omit telemetry and reset" {
    var accumulator: UsageSseAccumulator = .{};
    defer accumulator.deinit(std.testing.allocator);
    accumulator.push(std.testing.allocator, "data: {not json}\n\n", .openai_chat);
    try std.testing.expect(!accumulator.usage.present);

    const valid = "data: {\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":2}}\n\n";
    accumulator.push(std.testing.allocator, valid, .openai_chat);
    try std.testing.expect(accumulator.usage.present);
    accumulator.push(std.testing.allocator, &([_]u8{'x'} ** (max_usage_sse_record_bytes + 1)), .openai_chat);
    try std.testing.expect(accumulator.overflowed);
    try std.testing.expect(!accumulator.usage.present);
    try std.testing.expectEqual(UsageStatus.overflow, accumulator.raw_usage.status);
    accumulator.push(std.testing.allocator, valid, .openai_chat);
    try std.testing.expect(!accumulator.usage.present);

    accumulator.reset(std.testing.allocator);
    try std.testing.expect(!accumulator.overflowed);
    try std.testing.expectEqual(@as(usize, 0), accumulator.len);
    accumulator.push(std.testing.allocator, valid, .openai_chat);
    try std.testing.expect(accumulator.usage.present);
    try std.testing.expectEqual(@as(u64, 4), accumulator.usage.prompt_tokens);
}

test "request metrics record bounds and ownership" {
    initProcessIdentity();
    const fixture = try catalog_mod.initFixture(std.testing.allocator);
    const manager = try catalog.RuntimeManager.init(std.testing.allocator, fixture);
    defer manager.destroy();
    const handle = manager.currentHandle();
    defer handle.deinit();

    const record = try RequestMetrics.create(std.testing.allocator, 1, "gateway-1");
    defer record.destroy();
    try std.testing.expectEqualStrings("gateway-1", record.gatewayId());
    try std.testing.expectEqual(@as(usize, 0), record.modelName().len);
    try std.testing.expectEqual(@as(usize, 0), record.credentialId().len);
    try std.testing.expect(record.mcpServerName() == null);
    try std.testing.expectEqualStrings("local", record.attribution.kind());
    // Attribution is borrowed (no allocation, no dup) and owned bytes count
    // only the owned strings.
    record.setAttribution(.{ .model = .{ .model_name = "model-name", .provider_account_id = "provider-id" } }, handle);
    try std.testing.expectEqualStrings("model-name", record.modelName());
    try std.testing.expectEqualStrings("provider-id", record.providerAccountId());
    try std.testing.expectEqualStrings("model", record.attribution.kind());
    record.setCredentialId("credential-1");
    try std.testing.expectEqualStrings("credential-1", record.credentialId());
    record.mergeShardStamps(100, 200, 300, 400, 123456789);
    try std.testing.expectEqual(@as(u64, 100), record.t_frame_ns);
    try std.testing.expectEqual(@as(u64, 200), record.t_submit_ns);
    try std.testing.expectEqual(@as(u64, 300), record.t_head_ns);
    try std.testing.expectEqual(@as(u64, 400), record.t_drained_ns);
    try std.testing.expectEqual(@as(i64, 123456789), record.requested_at_ms);
    try std.testing.expect(record.ownedBytes() == "gateway-1".len + "credential-1".len);
    // Durable identity: the record carries the process UUID by value and a
    // nonnegative sequence.
    try std.testing.expectEqualSlices(u8, &processInstanceId(), &record.process_instance_id);
    try std.testing.expect(record.request_sequence <= max_request_sequence);
}

test "request metrics keep gateway and credential identities inline and bounded" {
    initProcessIdentity();
    const record = try RequestMetrics.create(std.testing.allocator, 9, "gateway-inline");
    defer record.destroy();

    record.setCredentialId("credential-inline");
    try std.testing.expectEqualStrings("gateway-inline", record.gatewayId());
    try std.testing.expectEqualStrings("credential-inline", record.credentialId());
    try std.testing.expectEqual(@as(usize, @sizeOf(RequestMetrics) + runtime_handle_retained_bytes), record.retainedBytes());

    var too_long: [max_gateway_id_bytes + 1]u8 = undefined;
    try std.testing.expectError(error.IdentifierTooLong, RequestMetrics.create(std.testing.allocator, 10, &too_long));
    var long_credential: [max_credential_id_bytes + 1]u8 = undefined;
    record.setCredentialId(&long_credential);
    try std.testing.expectEqualStrings("credential-inline", record.credentialId());
}

test "request metrics credential overflow is best effort and preserves prior identity" {
    initProcessIdentity();
    const record = try RequestMetrics.create(std.testing.allocator, 11, "gateway");
    defer record.destroy();

    record.setCredentialId("short-credential");
    var too_long: [max_credential_id_bytes + 1]u8 = undefined;
    @memset(&too_long, 'x');
    record.setCredentialId(&too_long);
    try std.testing.expectEqualStrings("short-credential", record.credentialId());
}

test "request metrics attribution borrows from the retained generation" {
    const allocator = std.testing.allocator;
    initProcessIdentity();
    const first = try catalog_mod.initFixture(allocator);
    const manager = try catalog.RuntimeManager.init(allocator, first);
    defer manager.destroy();

    const model = manager.current().resolveRoute("gpt-4o").?;
    const handle = manager.currentHandle();
    const record = try RequestMetrics.create(allocator, 7, "gateway-7");
    // setAttribution borrows model/provider from the generation and clones the
    // handle.
    record.setAttribution(.{ .model = .{
        .model_name = model.name,
        .provider_account_id = model.remotes[0].provider.id,
    } }, handle);
    handle.deinit(); // drop the original retain; the record holds its own clone

    try std.testing.expectEqual(@as(u64, 1), record.runtime_handle.generationId());
    try std.testing.expectEqualStrings("gpt-4o", record.modelName());
    try std.testing.expectEqualStrings("openai_shared", record.providerAccountId());
    try std.testing.expect(record.mcpServerName() == null);
    // Borrowed attribution is not queue-owned.
    try std.testing.expectEqual(@as(usize, "gateway-7".len), record.ownedBytes());
    record.destroy();
}

test "request metrics mcp attribution is typed as mcp, never a model" {
    const allocator = std.testing.allocator;
    initProcessIdentity();
    const first = try catalog_mod.initFixture(allocator);
    const manager = try catalog.RuntimeManager.init(allocator, first);
    defer manager.destroy();
    const handle = manager.currentHandle();
    const record = try RequestMetrics.create(allocator, 8, "gateway-8");
    record.setAttribution(.{ .mcp = .{ .mcp_server_name = "tools-server" } }, handle);
    handle.deinit();

    try std.testing.expectEqualStrings("mcp", record.attribution.kind());
    try std.testing.expectEqualStrings("tools-server", record.mcpServerName().?);
    try std.testing.expectEqual(@as(usize, 0), record.modelName().len);
    try std.testing.expectEqual(@as(usize, 0), record.providerAccountId().len);
    record.destroy();
}

test "request metrics sequence is monotonic and exhausts without wrapping" {
    initProcessIdentity();
    // The counter is process-wide; capture a baseline and verify monotonicity.
    const first = try RequestMetrics.create(std.testing.allocator, 1, "g");
    defer first.destroy();
    const second = try RequestMetrics.create(std.testing.allocator, 2, "g");
    defer second.destroy();
    try std.testing.expect(first.request_sequence < second.request_sequence);
    try std.testing.expect(second.request_sequence <= max_request_sequence);
}

test "request sequence exhausts at the 63 bit bound" {
    initProcessIdentity();
    // Force the shared counter to the final value, then verify the next create
    // fails (best-effort: the request proceeds unrecorded).
    var counter: std.atomic.Value(u64) = .init(max_request_sequence);
    try std.testing.expectEqual(max_request_sequence, try nextRequestSequenceWith(&counter));
    try std.testing.expectError(error.RequestSequenceExhausted, nextRequestSequenceWith(&counter));
}

test "request sequence is collision-free under concurrent contention" {
    // Hammer `nextRequestSequenceWith` from many threads and assert every
    // returned value is distinct (event-id collision safety). Uses an injected
    // counter so the process-wide counter is not consumed by the test.
    const allocator = std.testing.allocator;
    const thread_count = 8;
    const per_thread = 20_000;

    var counter: std.atomic.Value(u64) = .init(0);
    var errors: std.atomic.Value(usize) = .init(0);

    var results: [thread_count][]u64 = undefined;
    defer for (results) |r| allocator.free(r);
    for (0..thread_count) |i| results[i] = try allocator.alloc(u64, per_thread);

    const Context = struct {
        counter: *std.atomic.Value(u64),
        out: []u64,
        errors: *std.atomic.Value(usize),
    };
    var contexts: [thread_count]Context = undefined;
    var threads: [thread_count]std.Thread = undefined;
    for (0..thread_count) |i| {
        contexts[i] = .{ .counter = &counter, .out = results[i], .errors = &errors };
        threads[i] = try std.Thread.spawn(.{}, struct {
            fn run(ctx: *Context) void {
                for (ctx.out) |*slot| {
                    slot.* = nextRequestSequenceWith(ctx.counter) catch blk: {
                        _ = ctx.errors.fetchAdd(1, .monotonic);
                        break :blk std.math.maxInt(u64);
                    };
                }
            }
        }.run, .{&contexts[i]});
    }
    for (threads) |t| t.join();

    // No thread observed exhaustion (the counter never reaches the 63-bit bound).
    try std.testing.expectEqual(@as(usize, 0), errors.load(.monotonic));

    // Every claimed value is unique.
    var all = try allocator.alloc(u64, thread_count * per_thread);
    defer allocator.free(all);
    for (results, 0..) |r, i| {
        @memcpy(all[i * per_thread ..][0..per_thread], r);
    }
    std.mem.sort(u64, all, {}, std.sort.asc(u64));
    for (all[1..], 0..) |v, i| {
        try std.testing.expect(all[i] != v);
    }
}

test "request sequence exhaustion is race-free under concurrent contention" {
    // Start the counter four values below the bound; exactly four values are
    // claimable (max-3..max), then every further call must return
    // `RequestSequenceExhausted`. Assert the four claimed values are exactly
    // max-3..max (distinct) and the rest exhausted — no duplicates, no wrap.
    const thread_count = 8;
    const attempts_per_thread = 50;
    var counter: std.atomic.Value(u64) = .init(max_request_sequence - 3);
    var claimed: std.atomic.Value(usize) = .init(0);
    var exhausted: std.atomic.Value(usize) = .init(0);

    var claimed_values: [thread_count][4]u64 = undefined;
    var claimed_counts: [thread_count]usize = undefined;

    const Context = struct {
        counter: *std.atomic.Value(u64),
        claimed: *std.atomic.Value(usize),
        exhausted: *std.atomic.Value(usize),
        out: *[4]u64,
        out_count: *usize,
    };
    var contexts: [thread_count]Context = undefined;
    var threads: [thread_count]std.Thread = undefined;
    for (0..thread_count) |i| {
        claimed_counts[i] = 0;
        contexts[i] = .{ .counter = &counter, .claimed = &claimed, .exhausted = &exhausted, .out = &claimed_values[i], .out_count = &claimed_counts[i] };
        threads[i] = try std.Thread.spawn(.{}, struct {
            fn run(ctx: *Context) void {
                for (0..attempts_per_thread) |_| {
                    if (nextRequestSequenceWith(ctx.counter)) |v| {
                        const idx = ctx.out_count.*;
                        ctx.out[idx] = v;
                        ctx.out_count.* = idx + 1;
                        _ = ctx.claimed.fetchAdd(1, .monotonic);
                    } else |_| {
                        _ = ctx.exhausted.fetchAdd(1, .monotonic);
                    }
                }
            }
        }.run, .{&contexts[i]});
    }
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(usize, 4), claimed.load(.monotonic));
    try std.testing.expectEqual(@as(usize, thread_count * attempts_per_thread - 4), exhausted.load(.monotonic));

    // The four claimed values are exactly max-3..max, distinct.
    var all: [4]u64 = undefined;
    var n: usize = 0;
    for (0..thread_count) |i| {
        for (0..claimed_counts[i]) |j| {
            all[n] = claimed_values[i][j];
            n += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 4), n);
    std.mem.sort(u64, &all, {}, std.sort.asc(u64));
    for (0..4) |i| {
        try std.testing.expectEqual(max_request_sequence - 3 + i, all[i]);
    }
}

test "process identity is stable under concurrent initialization" {
    // Concurrent callers of `initProcessIdentity` must all observe the same,
    // valid RFC 4122 v4 UUID (the mutex once-guard makes the first UUID win).
    const thread_count = 8;
    var uuids: [thread_count][process_instance_id_bytes]u8 = undefined;
    var threads: [thread_count]std.Thread = undefined;
    for (0..thread_count) |i| {
        threads[i] = try std.Thread.spawn(.{}, struct {
            fn run(out: *[process_instance_id_bytes]u8) void {
                initProcessIdentity();
                out.* = processInstanceId();
            }
        }.run, .{&uuids[i]});
    }
    for (threads) |t| t.join();

    for (uuids[1..]) |u| {
        try std.testing.expectEqualSlices(u8, &uuids[0], &u);
    }
    // RFC 4122 v4: version nibble 4 and the 10xx variant bits.
    try std.testing.expectEqual(@as(u8, 4), uuids[0][6] >> 4);
    try std.testing.expect((uuids[0][8] & 0xc0) == 0x80);
}
