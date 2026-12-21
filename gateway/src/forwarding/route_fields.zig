const std = @import("std");
const http = @import("kosmoy-gateway-http");
const runtime = @import("kosmoy-gateway-catalog");
const json = http.routing_json;
const preparer = @import("preparer.zig");

pub const max_encoded_model_name_bytes = runtime.max_model_name_bytes * 6;

const RoutingKey = enum { model, stream, other };

// Routing fields read from a forwarded body: the top-level "model" string and
// the optional top-level "stream" boolean. Shared by every wire-format adapter
// (chat and messages) because each shape carries these two fields at the top
// level. No provider or gateway dependency: this module only scans bytes.
pub const RouteFields = struct {
    // Byte span of the model value content (quotes excluded), used to splice an
    // aliased upstream model name without re-scanning the body.
    model_span: json.Span,
    model_name: json.DecodedString,
    stream: ?bool,

    pub fn deinit(self: RouteFields, allocator: std.mem.Allocator) void {
        self.model_name.deinit(allocator);
    }
};

// Read the routing fields from a forwarded body. Only the top-level "model"
// string and the top-level "stream" boolean are interpreted; unknown fields are
// skipped without validating their contents. The complete top-level skeleton is
// scanned so duplicate routing keys cannot make the gateway and provider select
// different behavior. Returns null for a missing or non-string model or an
// invalid stream value; malformed routing structure is reported.
pub fn extractRouteFields(allocator: std.mem.Allocator, body: []const u8) !?RouteFields {
    var cursor: usize = 0;
    var model_span: ?json.Span = null;
    var model_name: ?json.DecodedString = null;
    defer if (model_name) |name| name.deinit(allocator);
    var stream: ?bool = null;
    var saw_stream = false;
    while (try json.nextField(body, &cursor)) |field| {
        switch (try routingKey(field.key)) {
            .model => {
                if (field.kind != .string or model_span != null) return null;
                if (field.value.len > max_encoded_model_name_bytes) return null;
                model_span = field.span;
                model_name = try json.decodeString(allocator, field.value);
            },
            .stream => {
                if (saw_stream) return null;
                saw_stream = true;
                stream = switch (field.kind) {
                    .true_lit => true,
                    .false_lit => false,
                    .null_lit => null,
                    else => return null,
                };
            },
            .other => {},
        }
    }
    const span = model_span orelse return null;
    const decoded_name = model_name.?;
    model_name = null;
    return .{ .model_span = span, .model_name = decoded_name, .stream = stream };
}

fn routingKey(raw: []const u8) json.Error!RoutingKey {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) {
        if (std.mem.eql(u8, raw, "model")) return .model;
        if (std.mem.eql(u8, raw, "stream")) return .stream;
        return .other;
    }
    if (try json.stringEquals(raw, "model")) return .model;
    if (try json.stringEquals(raw, "stream")) return .stream;
    return .other;
}

pub fn spliceModel(allocator: std.mem.Allocator, body: *preparer.OwnedBody, span: json.Span, upstream_model: []const u8) !void {
    // Every byte outside the model value is preserved verbatim, including
    // whitespace, field order, numbers, and nested fields. Only the model value
    // is replaced, JSON-escaped into place.
    var logical_len = body.bytes.len;
    try json.spliceStringOwned(allocator, &body.allocation, &logical_len, span, upstream_model, http.max_body_bytes);
    body.setLength(logical_len);
}
