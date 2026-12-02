const std = @import("std");

// Minimal HTTP/1 parsing and framing.
//
// The parser builds a zero-copy view over request-line and header bytes.  The
// body is intentionally left as a raw byte slice for endpoint-specific handling.
pub const max_header_bytes = 16 * 1024;
pub const max_body_bytes = 16 * 1024 * 1024;
pub const max_request_bytes = max_header_bytes + 4 + max_body_bytes;

pub const Error = error{
    InvalidRequest,
    RequestTooLarge,
};

pub const Request = struct {
    method: []const u8,
    path: []const u8,
    version: []const u8,
    headers: []const u8,
    body: []const u8,

    pub fn headerIterator(self: Request) HeaderIterator {
        return .{ .it = std.mem.splitSequence(u8, self.headers, "\r\n"), .done = self.headers.len == 0 };
    }
};

pub const ParsedRequest = struct {
    request: Request,
    frame_len: usize,
    body_offset: usize,
    keep_alive: bool,
};

pub const ParsedHead = struct {
    request: Request,
    body_offset: usize,
    content_length: usize,
    keep_alive: bool,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const HeaderIterator = struct {
    it: std.mem.SplitIterator(u8, .sequence),
    done: bool,

    pub fn next(self: *HeaderIterator) Error!?Header {
        if (self.done) return null;
        const line = self.it.next() orelse return null;
        return try parseHeaderLine(line);
    }
};

const HeadFields = struct {
    method: []const u8,
    path: []const u8,
    version: []const u8,
    header_lines: []const u8,
    content_length: usize,
    keep_alive: bool,
};

pub fn parseRequest(bytes: []const u8) Error!Request {
    const parsed = (try parse(bytes)) orelse return error.InvalidRequest;
    return parsed.request;
}

pub fn parse(bytes: []const u8) Error!?ParsedRequest {
    // Error!?ParsedRequest means three outcomes:
    //   error.InvalidRequest / RequestTooLarge: close the connection.
    //   null: valid so far, but more bytes are needed.
    //   ParsedRequest: one complete request is available.
    const head = (try parseHead(bytes)) orelse return null;
    const frame_len = head.body_offset + head.content_length;
    // Headers are complete but the body may still be arriving.  Returning null
    // lets the shard keep the bytes and wait for more data without allocating a
    // partially parsed request object.
    if (bytes.len < frame_len) return null;
    return .{
        .request = .{
            .method = head.request.method,
            .path = head.request.path,
            .version = head.request.version,
            .headers = head.request.headers,
            .body = bytes[head.body_offset..frame_len],
        },
        .frame_len = frame_len,
        .body_offset = head.body_offset,
        .keep_alive = head.keep_alive,
    };
}

pub fn parseHead(bytes: []const u8) Error!?ParsedHead {
    const header_end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse {
        if (bytes.len > max_header_bytes) return error.RequestTooLarge;
        return null;
    };
    if (header_end > max_header_bytes) return error.RequestTooLarge;
    const fields = try parseHeadFields(bytes[0..header_end]);
    return .{
        .request = .{
            .method = fields.method,
            .path = fields.path,
            .version = fields.version,
            .headers = fields.header_lines,
            .body = "",
        },
        .body_offset = header_end + 4,
        .content_length = fields.content_length,
        .keep_alive = fields.keep_alive,
    };
}

fn parseHeadFields(headers: []const u8) Error!HeadFields {
    const maybe_request_line_end = std.mem.indexOf(u8, headers, "\r\n");
    const request_line_end = maybe_request_line_end orelse headers.len;
    const request_line = headers[0..request_line_end];
    const first_space = std.mem.indexOfScalar(u8, request_line, ' ') orelse return error.InvalidRequest;
    const second_space_rel = std.mem.indexOfScalar(u8, request_line[first_space + 1 ..], ' ') orelse return error.InvalidRequest;
    const second_space = first_space + 1 + second_space_rel;
    const method = request_line[0..first_space];
    const path = request_line[first_space + 1 .. second_space];
    const version = request_line[second_space + 1 ..];
    if (method.len == 0 or path.len == 0 or version.len == 0 or std.mem.indexOfScalar(u8, version, ' ') != null) return error.InvalidRequest;
    for (method) |ch| if (!isTokenChar(ch)) return error.InvalidRequest;
    for (path) |ch| if (ch <= ' ' or ch == 0x7f) return error.InvalidRequest;
    if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0")) return error.InvalidRequest;

    var keep_alive = std.mem.eql(u8, version, "HTTP/1.1");
    var saw_connection_close = false;
    var saw_connection_keep_alive = false;
    var content_length: usize = 0;
    var saw_content_length = false;
    const header_lines = if (maybe_request_line_end) |_| headers[request_line_end + 2 ..] else "";
    if (header_lines.len != 0) {
        var it = std.mem.splitSequence(u8, header_lines, "\r\n");
        while (it.next()) |line| {
            const header = try parseHeaderLine(line);
            if (std.ascii.eqlIgnoreCase(header.name, "content-length")) {
                // Never reconcile duplicate lengths, even when their values are
                // equal. Different HTTP hops do not agree on every reconciliation
                // rule, and that disagreement is enough to turn a second request
                // into the first request's body (request smuggling).
                if (saw_content_length) return error.InvalidRequest;
                saw_content_length = true;
                content_length = try parseContentLength(header.value);
                if (content_length > max_body_bytes) return error.RequestTooLarge;
            } else if (std.ascii.eqlIgnoreCase(header.name, "transfer-encoding")) {
                // This server frames request bodies only by Content-Length. It is
                // safer to reject every transfer coding than to let a proxy and
                // the gateway choose different message boundaries.
                return error.InvalidRequest;
            } else if (std.ascii.eqlIgnoreCase(header.name, "connection")) {
                saw_connection_close = saw_connection_close or containsToken(header.value, "close");
                saw_connection_keep_alive = saw_connection_keep_alive or containsToken(header.value, "keep-alive");
            }
        }
    }
    if (saw_connection_close) {
        keep_alive = false;
    } else if (saw_connection_keep_alive) {
        keep_alive = true;
    }

    return .{
        .method = method,
        .path = path,
        .version = version,
        .header_lines = header_lines,
        .content_length = content_length,
        .keep_alive = keep_alive,
    };
}

// RFC 9110 `Content-Length = 1*DIGIT`. `std.fmt.parseUnsigned` alone also
// accepts `_` digit separators ("1_0" is 10), so a proxy that rejects or reads
// such a value differently would disagree with the gateway about where the
// body ends (request smuggling). Only ASCII digits are accepted; an
// overflowing value is invalid as well.
fn parseContentLength(value: []const u8) Error!usize {
    if (value.len == 0) return error.InvalidRequest;
    for (value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidRequest;
    return std.fmt.parseUnsigned(usize, value, 10) catch error.InvalidRequest;
}

fn parseHeaderLine(line: []const u8) Error!Header {
    if (line.len == 0 or line[0] == ' ' or line[0] == '\t') return error.InvalidRequest;
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidRequest;
    const name = line[0..colon];
    if (name.len == 0) return error.InvalidRequest;
    for (name) |ch| if (!isTokenChar(ch)) return error.InvalidRequest;

    const raw_value = line[colon + 1 ..];
    for (raw_value) |ch| {
        if ((ch < 0x20 and ch != '\t') or ch == 0x7f) return error.InvalidRequest;
    }
    return .{ .name = name, .value = trim(raw_value) };
}

fn isTokenChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or switch (ch) {
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

fn containsToken(value: []const u8, token: []const u8) bool {
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |part| {
        if (std.ascii.eqlIgnoreCase(trim(part), token)) return true;
    }
    return false;
}

fn trim(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t");
}

test "incremental parse distinguishes incomplete input and preserves a pipeline" {
    try std.testing.expectEqual(@as(?ParsedRequest, null), try parse("POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\nhell"));
    try std.testing.expectError(error.InvalidRequest, parse("POST / HTTP/1.1\r\nContent-Length: nope\r\n\r\n"));

    const first = "POST /first HTTP/1.1\r\nContent-Length: 4\r\n\r\nbody";
    const second = "GET /second HTTP/1.1\r\n\r\n";
    const bytes = first ++ second;
    const parsed = (try parse(bytes)).?;
    try std.testing.expectEqual(first.len, parsed.frame_len);
    try std.testing.expectEqualStrings("body", parsed.request.body);
    try std.testing.expectEqualStrings(second, bytes[parsed.frame_len..]);
}

test "request head is available before its declared body" {
    const bytes = "POST /chat/completions HTTP/1.1\r\nAuthorization: Bearer token\r\nContent-Length: 100\r\n\r\npartial";
    const head = (try parseHead(bytes)).?;
    try std.testing.expectEqualStrings("/chat/completions", head.request.path);
    try std.testing.expectEqual(@as(usize, 100), head.content_length);
    try std.testing.expectEqual(@as(?ParsedRequest, null), try parse(bytes));
}

test "content length accepts only ascii digits" {
    // Values as the header parser hands them over (OWS already trimmed).
    // `1_0` is the case the digit check exists for: `std.fmt.parseUnsigned`
    // reads it as 10.
    try std.testing.expectError(error.InvalidRequest, parseContentLength("1_0"));
    // Regression guards: parseUnsigned already rejects these today; the
    // digit-only rule keeps them rejected whatever the std parser accepts.
    for ([_][]const u8{ "+1", " 1", "0x1", "1 0", "-1", "", "99999999999999999999999" }) |value| {
        try std.testing.expectError(error.InvalidRequest, parseContentLength(value));
    }
    try std.testing.expectEqual(@as(usize, 10), try parseContentLength("10"));
    try std.testing.expectEqual(@as(usize, 0), try parseContentLength("000"));

    // On the wire, the fixed case first, then the guards: separators, signs
    // and radix prefixes close the connection instead of framing a body;
    // optional whitespace around the value is OWS.
    try std.testing.expectError(error.InvalidRequest, parse("POST / HTTP/1.1\r\nContent-Length: 1_0\r\n\r\n0123456789"));
    for ([_][]const u8{
        "POST / HTTP/1.1\r\nContent-Length: +1\r\n\r\nx",
        "POST / HTTP/1.1\r\nContent-Length: 0x1\r\n\r\nx",
        "POST / HTTP/1.1\r\nContent-Length: 1 0\r\n\r\n0123456789",
        "POST / HTTP/1.1\r\nContent-Length:\r\n\r\n",
    }) |bytes| try std.testing.expectError(error.InvalidRequest, parse(bytes));
    const spaced = (try parse("POST / HTTP/1.1\r\nContent-Length: \t 1 \r\n\r\nx")).?;
    try std.testing.expectEqualStrings("x", spaced.request.body);
}

test "connection close wins across repeated fields" {
    const first = (try parse("GET / HTTP/1.1\r\nConnection: close\r\nConnection: keep-alive\r\n\r\n")).?;
    const second = (try parse("GET / HTTP/1.1\r\nConnection: keep-alive\r\nConnection: close\r\n\r\n")).?;
    try std.testing.expect(!first.keep_alive);
    try std.testing.expect(!second.keep_alive);
}
