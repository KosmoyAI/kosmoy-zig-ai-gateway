const std = @import("std");

// Field reader for the top-level object of a JSON request body.
//
// This is a router's reader, not a JSON validator. Endpoint preparation needs
// only a few top-level routing fields (for chat completions: `model` and
// `stream`) and never parses the value grammar of unknown fields. Callers may
// still scan the complete top-level skeleton to reject ambiguous duplicate
// routing keys. Two properties hold for every scanned byte:
//
//   - String values are skipped with full backslash-escape handling, so a quote
//     inside a string can never be mistaken for a field boundary.
//   - Nested objects and arrays are balanced by their brackets, so a nested
//     `"model"` key is never confused with the top-level one.
//
// Content that the scanner jumps over is not validated. A malformed number,
// literal, or nested value is skipped like any other token and forwarded
// upstream unchanged. The top-level skeleton itself must stay readable: a
// structural break before the object closes returns `error.Malformed`, which
// callers map to their local 400 response.

pub const Error = error{Malformed};

// Structural depth inspected while locating top-level routing fields. Unknown
// values are not semantically validated, but matching container delimiters must
// remain bounded and unambiguous.
pub const max_container_depth = 128;

pub const ValueKind = enum {
    string,
    object,
    array,
    true_lit,
    false_lit,
    null_lit,
    // Numbers and any unrecognized token. The reader does not validate these;
    // it only needs to consume them.
    other,
};

// A byte range inside the request body. `spliceString` uses this to replace the
// model value without re-scanning the body.
pub const Span = struct {
    start: usize,
    end: usize,

    pub fn len(self: Span) usize {
        return self.end - self.start;
    }
};

pub const Field = struct {
    // Raw key bytes; JSON escapes are left untouched.
    key: []const u8,
    kind: ValueKind,
    // For `.string` the value content between the quotes (escapes untouched);
    // for every other kind the raw value bytes.
    value: []const u8,
    // Byte span of `value` inside the body.
    span: Span,
};

pub const DecodedString = union(enum) {
    borrowed: []const u8,
    owned: struct {
        storage: []u8,
        value: []const u8,
    },

    pub fn value(self: DecodedString) []const u8 {
        return switch (self) {
            .borrowed => |value_bytes| value_bytes,
            .owned => |owned| owned.value,
        };
    }

    pub fn deinit(self: DecodedString, allocator: std.mem.Allocator) void {
        switch (self) {
            .borrowed => {},
            .owned => |owned| allocator.free(owned.storage),
        }
    }
};

// Iterate the fields of the top-level JSON object in `body`.
//
// `cursor` must be zero-initialized by the caller and is advanced across calls.
// Returns one field per top-level member, `null` when the object closes, and
// `error.Malformed` when the top-level skeleton breaks before that point —
// including a body that ends before the closing brace. Callers stop early once
// they have the fields they need; everything after that position is never read
// again, so a call that ends there is not required to validate the rest.
pub fn nextField(body: []const u8, cursor: *usize) Error!?Field {
    if (cursor.* == 0) {
        skipWhitespace(body, cursor);
        if (cursor.* >= body.len or body[cursor.*] != '{') return error.Malformed;
        cursor.* += 1;
    } else {
        // A readable top-level member boundary is required even though unknown
        // values are otherwise left for the provider to validate.
        skipWhitespace(body, cursor);
        if (cursor.* >= body.len) return error.Malformed;
        if (body[cursor.*] == '}') return null;
        if (body[cursor.*] != ',') return error.Malformed;
        cursor.* += 1;
        skipWhitespace(body, cursor);
        if (cursor.* >= body.len or body[cursor.*] == '}') return error.Malformed;
    }
    skipWhitespace(body, cursor);
    if (cursor.* >= body.len) return error.Malformed; // object never closed
    if (body[cursor.*] == '}') return null; // object closed

    if (body[cursor.*] != '"') return error.Malformed;
    const key_open = cursor.* + 1;
    try skipString(body, cursor);
    const key = body[key_open .. cursor.* - 1];

    skipWhitespace(body, cursor);
    if (cursor.* >= body.len or body[cursor.*] != ':') return error.Malformed;
    cursor.* += 1;
    skipWhitespace(body, cursor);
    if (cursor.* >= body.len) return error.Malformed;

    const kind = peekKind(body, cursor.*);
    var field = Field{ .key = key, .kind = kind, .value = &.{}, .span = .{ .start = cursor.*, .end = cursor.* } };
    switch (kind) {
        .string => {
            field.span.start = cursor.* + 1;
            try skipString(body, cursor);
            field.span.end = cursor.* - 1;
            field.value = body[field.span.start..field.span.end];
        },
        .object => try skipContainer(body, cursor, '}'),
        .array => try skipContainer(body, cursor, ']'),
        .true_lit, .false_lit, .null_lit => try skipLiteral(body, cursor, kind),
        .other => {
            const before = cursor.*;
            skipToken(body, cursor);
            // A value that is immediately a structural delimiter means the
            // object skeleton is broken, e.g. `"x":}` or `"x":,]`.
            if (cursor.* == before) return error.Malformed;
        },
    }
    if (kind != .string) {
        field.span.end = cursor.*;
        field.value = body[field.span.start..field.span.end];
    }
    return field;
}

// Replace the value content at `span` (quotes excluded) with a JSON-escaped
// copy of `replacement`, keeping every other byte of `body` exactly as it was.
// Consumes and returns the one owned allocation (possibly reallocated).
pub fn spliceStringOwned(allocator: std.mem.Allocator, allocation: *[]u8, logical_len: *usize, span: Span, replacement: []const u8, max_output_len: usize) !void {
    if (span.start > span.end or span.end > logical_len.*) return error.InvalidSpan;
    const escaped_len = try escapedStringLength(replacement);
    const retained_len = logical_len.* - span.len();
    const output_len = std.math.add(usize, retained_len, escaped_len) catch return error.OutputTooLarge;
    if (output_len > max_output_len) return error.OutputTooLarge;

    const allocation_start = @intFromPtr(allocation.ptr);
    const allocation_end = allocation_start + allocation.len;
    const replacement_start = @intFromPtr(replacement.ptr);
    const replacement_end = replacement_start + replacement.len;
    var replacement_copy: ?[]u8 = null;
    defer if (replacement_copy) |copy| allocator.free(copy);
    const stable_replacement = if (replacement_start < allocation_end and replacement_end > allocation_start) blk: {
        replacement_copy = try allocator.dupe(u8, replacement);
        break :blk replacement_copy.?;
    } else replacement;

    const old_len = logical_len.*;
    if (output_len > allocation.len) {
        allocation.* = try allocator.realloc(allocation.*, output_len);
    }
    const out = allocation.*;
    const suffix_len = old_len - span.end;
    const destination = span.start + escaped_len;
    if (destination > span.end) {
        std.mem.copyBackwards(u8, out[destination .. destination + suffix_len], out[span.end .. span.end + suffix_len]);
    } else {
        std.mem.copyForwards(u8, out[destination .. destination + suffix_len], out[span.end .. span.end + suffix_len]);
    }
    _ = writeEscapedString(out[span.start .. span.start + escaped_len], stable_replacement);
    logical_len.* = output_len;
}

// Compatibility helper for callers that do not own the input allocation.
pub fn spliceString(allocator: std.mem.Allocator, body: []const u8, span: Span, replacement: []const u8, max_output_len: usize) ![]u8 {
    const owned = try allocator.dupe(u8, body);
    errdefer allocator.free(owned);
    var result = owned;
    var logical_len = result.len;
    try spliceStringOwned(allocator, &result, &logical_len, span, replacement, max_output_len);
    if (result.len != logical_len) result = try allocator.realloc(result, logical_len);
    return result;
}

// Escape `value` for embedding inside a JSON string literal. Only characters
// that require escaping are expanded; every other byte is copied verbatim.
pub fn escapeString(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    const output_len = try escapedStringLength(value);
    const out = try allocator.alloc(u8, output_len);
    _ = writeEscapedString(out, value);
    return out;
}

fn escapedStringLength(value: []const u8) !usize {
    var output_len: usize = 0;
    for (value) |ch| {
        const encoded_len: usize = switch (ch) {
            '"', '\\', 0x08, 0x09, 0x0a, 0x0c, 0x0d => 2,
            else => if (ch < 0x20) 6 else 1,
        };
        output_len = std.math.add(usize, output_len, encoded_len) catch return error.OutputTooLarge;
    }
    return output_len;
}

fn writeEscapedString(out: []u8, value: []const u8) usize {
    var written: usize = 0;
    for (value) |ch| {
        switch (ch) {
            '"' => {
                out[written] = '\\';
                out[written + 1] = '"';
                written += 2;
            },
            '\\' => {
                out[written] = '\\';
                out[written + 1] = '\\';
                written += 2;
            },
            0x08 => {
                out[written] = '\\';
                out[written + 1] = 'b';
                written += 2;
            },
            0x09 => {
                out[written] = '\\';
                out[written + 1] = 't';
                written += 2;
            },
            0x0a => {
                out[written] = '\\';
                out[written + 1] = 'n';
                written += 2;
            },
            0x0c => {
                out[written] = '\\';
                out[written + 1] = 'f';
                written += 2;
            },
            0x0d => {
                out[written] = '\\';
                out[written + 1] = 'r';
                written += 2;
            },
            else => {
                if (ch < 0x20) {
                    const hex = "0123456789abcdef";
                    out[written] = '\\';
                    out[written + 1] = 'u';
                    out[written + 2] = '0';
                    out[written + 3] = '0';
                    out[written + 4] = hex[ch >> 4];
                    out[written + 5] = hex[ch & 0x0f];
                    written += 6;
                } else {
                    out[written] = ch;
                    written += 1;
                }
            },
        }
    }
    std.debug.assert(written == out.len);
    return written;
}

// Compare raw JSON string content with decoded UTF-8 bytes. This validates the
// complete key even after a mismatch, because an invalid escaped key could
// otherwise conceal a routing field.
pub fn stringEquals(raw: []const u8, expected: []const u8) Error!bool {
    var raw_index: usize = 0;
    var expected_index: usize = 0;
    var equal = true;
    while (raw_index < raw.len) {
        if (raw[raw_index] == '\\') {
            var encoded: [4]u8 = undefined;
            const decoded = try decodeEscape(raw, &raw_index, &encoded);
            compareDecoded(decoded, expected, &expected_index, &equal);
            continue;
        }

        const segment_start = raw_index;
        while (raw_index < raw.len and raw[raw_index] != '\\') : (raw_index += 1) {
            if (raw[raw_index] < 0x20) return error.Malformed;
        }
        const segment = raw[segment_start..raw_index];
        if (!std.unicode.utf8ValidateSlice(segment)) return error.Malformed;
        compareDecoded(segment, expected, &expected_index, &equal);
    }
    return equal and expected_index == expected.len;
}

pub fn decodeString(allocator: std.mem.Allocator, raw: []const u8) !DecodedString {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) {
        _ = try stringEquals(raw, raw);
        return .{ .borrowed = raw };
    }

    // JSON escapes never decode to more bytes than their source spelling.
    const storage = try allocator.alloc(u8, raw.len);
    errdefer allocator.free(storage);
    var raw_index: usize = 0;
    var written: usize = 0;
    while (raw_index < raw.len) {
        if (raw[raw_index] == '\\') {
            var encoded: [4]u8 = undefined;
            const decoded = try decodeEscape(raw, &raw_index, &encoded);
            @memcpy(storage[written .. written + decoded.len], decoded);
            written += decoded.len;
            continue;
        }

        const segment_start = raw_index;
        while (raw_index < raw.len and raw[raw_index] != '\\') : (raw_index += 1) {
            if (raw[raw_index] < 0x20) return error.Malformed;
        }
        const segment = raw[segment_start..raw_index];
        if (!std.unicode.utf8ValidateSlice(segment)) return error.Malformed;
        @memcpy(storage[written .. written + segment.len], segment);
        written += segment.len;
    }
    return .{ .owned = .{ .storage = storage, .value = storage[0..written] } };
}

fn compareDecoded(decoded: []const u8, expected: []const u8, expected_index: *usize, equal: *bool) void {
    if (expected_index.* > expected.len or decoded.len > expected.len - expected_index.*) {
        equal.* = false;
        expected_index.* = expected.len;
        return;
    }
    if (!std.mem.eql(u8, decoded, expected[expected_index.* .. expected_index.* + decoded.len])) equal.* = false;
    expected_index.* += decoded.len;
}

fn decodeEscape(raw: []const u8, raw_index: *usize, encoded: *[4]u8) Error![]const u8 {
    std.debug.assert(raw[raw_index.*] == '\\');
    raw_index.* += 1;
    if (raw_index.* >= raw.len) return error.Malformed;
    const escaped = raw[raw_index.*];
    raw_index.* += 1;
    encoded[0] = switch (escaped) {
        '"', '\\', '/' => escaped,
        'b' => 0x08,
        'f' => 0x0c,
        'n' => 0x0a,
        'r' => 0x0d,
        't' => 0x09,
        'u' => return decodeUnicodeEscape(raw, raw_index, encoded),
        else => return error.Malformed,
    };
    return encoded[0..1];
}

fn decodeUnicodeEscape(raw: []const u8, raw_index: *usize, encoded: *[4]u8) Error![]const u8 {
    var codepoint = try parseHexQuad(raw, raw_index);
    if (codepoint >= 0xd800 and codepoint <= 0xdbff) {
        if (raw_index.* + 2 > raw.len or raw[raw_index.*] != '\\' or raw[raw_index.* + 1] != 'u') return error.Malformed;
        raw_index.* += 2;
        const low = try parseHexQuad(raw, raw_index);
        if (low < 0xdc00 or low > 0xdfff) return error.Malformed;
        codepoint = 0x10000 + ((codepoint - 0xd800) << 10) + (low - 0xdc00);
    } else if (codepoint >= 0xdc00 and codepoint <= 0xdfff) {
        return error.Malformed;
    }
    const len = std.unicode.utf8Encode(@intCast(codepoint), encoded) catch return error.Malformed;
    return encoded[0..len];
}

fn parseHexQuad(raw: []const u8, raw_index: *usize) Error!u21 {
    if (raw_index.* + 4 > raw.len) return error.Malformed;
    var value: u21 = 0;
    for (raw[raw_index.* .. raw_index.* + 4]) |digit| {
        value = (value << 4) | switch (digit) {
            '0'...'9' => digit - '0',
            'a'...'f' => digit - 'a' + 10,
            'A'...'F' => digit - 'A' + 10,
            else => return error.Malformed,
        };
    }
    raw_index.* += 4;
    return value;
}

fn peekKind(bytes: []const u8, index: usize) ValueKind {
    return switch (bytes[index]) {
        '"' => .string,
        '{' => .object,
        '[' => .array,
        't' => if (hasLiteral(bytes, index, "true")) .true_lit else .other,
        'f' => if (hasLiteral(bytes, index, "false")) .false_lit else .other,
        'n' => if (hasLiteral(bytes, index, "null")) .null_lit else .other,
        else => .other,
    };
}

fn hasLiteral(bytes: []const u8, index: usize, literal: []const u8) bool {
    if (!std.mem.startsWith(u8, bytes[index..], literal)) return false;
    const end = index + literal.len;
    return end == bytes.len or isValueBoundary(bytes[end]);
}

fn isValueBoundary(ch: u8) bool {
    return isWhitespace(ch) or ch == ',' or ch == '}' or ch == ']';
}

// Skip one string literal starting at `i` (the opening quote). Backslash
// escapes are honored so an escaped quote cannot end the string early.
fn skipString(bytes: []const u8, i: *usize) Error!void {
    const open = i.*;
    var search_from = open + 1;
    while (true) {
        const close = std.mem.indexOfScalarPos(u8, bytes, search_from, '"') orelse return error.Malformed;
        // A quote preceded by an odd number of backslashes is escaped.
        var backslashes: usize = 0;
        var p = close;
        while (p > open + 1 and bytes[p - 1] == '\\') {
            backslashes += 1;
            p -= 1;
        }
        if (backslashes % 2 == 0) {
            i.* = close + 1;
            return;
        }
        search_from = close + 1;
    }
}

// Skip a nested object or array by balancing brackets and skipping strings.
// The contents between the brackets are not validated.
fn skipContainer(bytes: []const u8, i: *usize, comptime close: u8) Error!void {
    var expected_closes: [max_container_depth]u8 = undefined;
    expected_closes[0] = close;
    var depth: usize = 1;
    i.* += 1;
    while (i.* < bytes.len) {
        if (bytes[i.*] == '"') {
            try skipString(bytes, i);
        } else if (bytes[i.*] == '{' or bytes[i.*] == '[') {
            if (depth == expected_closes.len) return error.Malformed;
            expected_closes[depth] = if (bytes[i.*] == '{') '}' else ']';
            depth += 1;
            i.* += 1;
        } else if (bytes[i.*] == '}' or bytes[i.*] == ']') {
            if (bytes[i.*] != expected_closes[depth - 1]) return error.Malformed;
            depth -= 1;
            i.* += 1;
            if (depth == 0) return;
        } else {
            i.* += 1;
        }
    }
    return error.Malformed;
}

fn skipLiteral(bytes: []const u8, i: *usize, kind: ValueKind) Error!void {
    const literal = switch (kind) {
        .true_lit => "true",
        .false_lit => "false",
        .null_lit => "null",
        else => unreachable,
    };
    if (!std.mem.startsWith(u8, bytes[i.*..], literal)) return error.Malformed;
    i.* += literal.len;
}

// Consume an unrecognized token (number or garbage) up to the next delimiter.
fn skipToken(bytes: []const u8, i: *usize) void {
    while (i.* < bytes.len) {
        switch (bytes[i.*]) {
            ' ', '\t', '\r', '\n', ',', '}', ']' => return,
            else => i.* += 1,
        }
    }
}

fn skipWhitespace(bytes: []const u8, i: *usize) void {
    while (i.* < bytes.len and isWhitespace(bytes[i.*])) i.* += 1;
}

fn isWhitespace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

test "json scan extracts top-level fields and skips nested values" {
    const body = "{\"model\":\"m\",\"messages\":[{\"role\":\"u\",\"content\":\"hi\"}],\"stream\":false,\"max\":1}";
    var cursor: usize = 0;

    const model = (try nextField(body, &cursor)).?;
    try std.testing.expectEqualStrings("model", model.key);
    try std.testing.expectEqual(@as(ValueKind, .string), model.kind);
    try std.testing.expectEqualStrings("m", model.value);
    try std.testing.expectEqual(@as(usize, 10), model.span.start);
    try std.testing.expectEqual(@as(usize, 11), model.span.end);

    const messages = (try nextField(body, &cursor)).?;
    try std.testing.expectEqualStrings("messages", messages.key);
    try std.testing.expectEqual(@as(ValueKind, .array), messages.kind);

    const stream = (try nextField(body, &cursor)).?;
    try std.testing.expectEqualStrings("stream", stream.key);
    try std.testing.expectEqual(@as(ValueKind, .false_lit), stream.kind);

    const max = (try nextField(body, &cursor)).?;
    try std.testing.expectEqualStrings("max", max.key);
    try std.testing.expectEqual(@as(ValueKind, .other), max.kind);

    try std.testing.expect((try nextField(body, &cursor)) == null);
}

test "json scan escapes do not break field boundaries" {
    const body = "{\"model\":\"m\",\"n\":\"a\\\"b,c:{\\\"model\\\":\\\"fake\\\"}\",\"stream\":true}";
    var cursor: usize = 0;

    const model = (try nextField(body, &cursor)).?;
    try std.testing.expectEqualStrings("model", model.key);
    try std.testing.expectEqualStrings("m", model.value);

    const n = (try nextField(body, &cursor)).?;
    try std.testing.expectEqualStrings("n", n.key);
    try std.testing.expectEqualStrings("a\\\"b,c:{\\\"model\\\":\\\"fake\\\"}", n.value);

    const stream = (try nextField(body, &cursor)).?;
    try std.testing.expectEqualStrings("stream", stream.key);
    try std.testing.expectEqual(@as(ValueKind, .true_lit), stream.kind);

    var adjacent_cursor: usize = 0;
    const adjacent = (try nextField("{\"x\":\"\\\"\"}", &adjacent_cursor)).?;
    try std.testing.expectEqualStrings("\\\"", adjacent.value);
    try std.testing.expect((try nextField("{\"x\":\"\\\"\"}", &adjacent_cursor)) == null);
}

test "json scan rejects a broken top-level skeleton" {
    const broken = [_][]const u8{
        "{\"model\":\"m\",\"x\":}",
        "{\"model\":\"m\",\"x\":,]",
        "{\"model\":\"m\" x}",
        "{\"model\":\"m\" \"stream\":false}",
        "{\"model\":\"m\",\"x\":[}]}",
        "{\"model\":\"m\",\"x\":\"unterminated",
        "{\"model\":\"m\",}",
        "{\"model\":\"m\"", // object never closes
        "{\"model\":\"m\",", // separator then EOF
        "not json",
        "[{\"model\":\"m\"}]",
        "",
    };
    for (broken) |body| {
        var cursor: usize = 0;
        // Every broken body must end in error.Malformed, never a clean null,
        // so a reader that needs more fields reports its local 400.
        var ended_in_error = false;
        while (true) {
            if (nextField(body, &cursor)) |field| {
                if (field == null) break;
            } else |_| {
                ended_in_error = true;
                break;
            }
        }
        try std.testing.expect(ended_in_error);
    }
}

test "json scan tolerates leading whitespace and empty objects" {
    var cursor: usize = 0;
    const padded = (try nextField("  {\"model\" : \"m\" }  ", &cursor)).?;
    try std.testing.expectEqualStrings("model", padded.key);
    try std.testing.expectEqualStrings("m", padded.value);

    var empty_cursor: usize = 0;
    try std.testing.expect((try nextField("{}", &empty_cursor)) == null);
}

test "json splice replaces only the model span byte-for-byte" {
    const body = "{\"model\":\"public-model\",\"metadata\":{\"model\":\"keep-me\"},\"stream\":true}";
    const span = Span{ .start = 10, .end = 22 };
    const out = try spliceString(std.testing.allocator, body, span, "provider-model", 1024);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("{\"model\":\"provider-model\",\"metadata\":{\"model\":\"keep-me\"},\"stream\":true}", out);
}

test "json escape and splice handle special characters" {
    const escaped = try escapeString(std.testing.allocator, "a\"b\\c\x01\n");
    defer std.testing.allocator.free(escaped);
    try std.testing.expectEqualStrings("a\\\"b\\\\c\\u0001\\n", escaped);

    const body = "{\"model\":\"x\",\"n\":1}";
    const out = try spliceString(std.testing.allocator, body, Span{ .start = 10, .end = 11 }, "q\"r", 1024);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("{\"model\":\"q\\\"r\",\"n\":1}", out);
}

test "json routing strings decode escapes and reject invalid spelling" {
    try std.testing.expect(try stringEquals("mo\\u0064el", "model"));
    try std.testing.expect(try stringEquals("stream", "stream"));
    try std.testing.expect(!try stringEquals("metadata", "model"));
    try std.testing.expectError(error.Malformed, stringEquals("mo\\x64el", "model"));
    try std.testing.expectError(error.Malformed, stringEquals("mo\\ud800del", "model"));

    const decoded = try decodeString(std.testing.allocator, "router\\u002dmodel");
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("router-model", decoded.value());
}

test "json splice enforces output bounds and survives allocation failure" {
    const body = "{\"model\":\"x\"}";
    try std.testing.expectError(error.OutputTooLarge, spliceString(
        std.testing.allocator,
        body,
        .{ .start = 10, .end = 11 },
        "expanded",
        body.len,
    ));
    try std.testing.expectError(error.InvalidSpan, spliceString(
        std.testing.allocator,
        body,
        .{ .start = 12, .end = 11 },
        "x",
        1024,
    ));

    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const output = try spliceString(allocator, body, .{ .start = 10, .end = 11 }, "provider", 1024);
            defer allocator.free(output);
        }
    }.run, .{});
}

test "json splice permits an empty replacement span" {
    const body = "{\"model\":\"x\"}";
    const out = try spliceString(std.testing.allocator, body, .{ .start = 10, .end = 10 }, "provider", 1024);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("{\"model\":\"providerx\"}", out);
    try std.testing.expectError(error.InvalidSpan, spliceString(std.testing.allocator, body, .{ .start = 99, .end = 99 }, "x", 1024));
}

test "owned json splice supports grow shrink and equal replacement" {
    const Case = struct { replacement: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .replacement = "provider-model", .expected = "{\"model\":\"provider-model\",\"tail\":true}" },
        .{ .replacement = "x", .expected = "{\"model\":\"x\",\"tail\":true}" },
        .{ .replacement = "same", .expected = "{\"model\":\"same\",\"tail\":true}" },
    };
    for (cases) |case| {
        const body = try std.testing.allocator.dupe(u8, "{\"model\":\"same\",\"tail\":true}");
        var allocation = body;
        var logical_len = body.len;
        try spliceStringOwned(std.testing.allocator, &allocation, &logical_len, .{ .start = 10, .end = 14 }, case.replacement, 1024);
        defer std.testing.allocator.free(allocation);
        try std.testing.expectEqualStrings(case.expected, allocation[0..logical_len]);
    }
}

test "owned json splice retains ownership and state on realloc failure" {
    const original = "{\"model\":\"x\",\"tail\":true}";
    var allocation = try std.testing.allocator.dupe(u8, original);
    defer std.testing.allocator.free(allocation);
    const original_ptr = allocation.ptr;
    var logical_len = allocation.len;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });

    try std.testing.expectError(error.OutOfMemory, spliceStringOwned(
        failing.allocator(),
        &allocation,
        &logical_len,
        .{ .start = 10, .end = 11 },
        "provider-model",
        1024,
    ));
    try std.testing.expectEqual(original_ptr, allocation.ptr);
    try std.testing.expectEqual(original.len, logical_len);
    try std.testing.expectEqualStrings(original, allocation[0..logical_len]);
}

test "owned json splice preserves state for invalid span" {
    const original = "{\"model\":\"x\"}";
    var allocation = try std.testing.allocator.dupe(u8, original);
    defer std.testing.allocator.free(allocation);
    const original_ptr = allocation.ptr;
    var logical_len = allocation.len;

    try std.testing.expectError(error.InvalidSpan, spliceStringOwned(
        std.testing.allocator,
        &allocation,
        &logical_len,
        .{ .start = 12, .end = 11 },
        "provider",
        1024,
    ));
    try std.testing.expectEqual(original_ptr, allocation.ptr);
    try std.testing.expectEqual(original.len, logical_len);
    try std.testing.expectEqualStrings(original, allocation[0..logical_len]);
}

test "owned json splice accepts exact output limit and rejects one byte over" {
    const max_output_len = 16 * 1024 * 1024;
    const original = "{\"model\":\"x\"}";
    const replacement_len = max_output_len - (original.len - 1);
    const replacement = try std.testing.allocator.alloc(u8, replacement_len + 1);
    defer std.testing.allocator.free(replacement);
    @memset(replacement, 'a');

    var exact = try std.testing.allocator.dupe(u8, original);
    defer std.testing.allocator.free(exact);
    var exact_len = exact.len;
    try spliceStringOwned(std.testing.allocator, &exact, &exact_len, .{ .start = 10, .end = 11 }, replacement[0..replacement_len], max_output_len);
    try std.testing.expectEqual(max_output_len, exact_len);
    try std.testing.expectEqualStrings("{\"model\":\"", exact[0..10]);
    try std.testing.expectEqualStrings("\"}", exact[exact_len - 2 .. exact_len]);

    var over = try std.testing.allocator.dupe(u8, original);
    defer std.testing.allocator.free(over);
    const original_ptr = over.ptr;
    var over_len = over.len;
    try std.testing.expectError(error.OutputTooLarge, spliceStringOwned(std.testing.allocator, &over, &over_len, .{ .start = 10, .end = 11 }, replacement, max_output_len));
    try std.testing.expectEqual(original_ptr, over.ptr);
    try std.testing.expectEqual(original.len, over_len);
    try std.testing.expectEqualStrings(original, over[0..over_len]);
}
