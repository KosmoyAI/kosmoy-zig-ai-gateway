const std = @import("std");

// Build one HTTP/1.1 response head. content_length == null selects
// transfer-encoding: chunked (streaming responses); any other value emits a
// content-length line. The connection token reflects the keep-alive decision
// already made by the caller. This is the single place that formats the
// downstream response grammar; the body is never copied here.
pub fn buildHead(
    allocator: std.mem.Allocator,
    status: u16,
    phrase: []const u8,
    content_type: []const u8,
    content_length: ?usize,
    keep_alive: bool,
) ![]u8 {
    const connection = if (keep_alive) "keep-alive" else "close";
    if (content_length) |length| {
        return std.fmt.allocPrint(
            allocator,
            "HTTP/1.1 {} {s}\r\ncontent-type: {s}\r\ncontent-length: {}\r\nconnection: {s}\r\n\r\n",
            .{ status, phrase, content_type, length, connection },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "HTTP/1.1 {} {s}\r\ncontent-type: {s}\r\ntransfer-encoding: chunked\r\nconnection: {s}\r\n\r\n",
        .{ status, phrase, content_type, connection },
    );
}

pub fn json(allocator: std.mem.Allocator, status: u16, phrase: []const u8, body: []const u8, keep_alive: bool) ![]u8 {
    const head = try buildHead(allocator, status, phrase, "application/json", body.len, keep_alive);
    defer allocator.free(head);
    return std.mem.concat(allocator, u8, &.{ head, body });
}

// A 401 carrying the route-specific error body and the bearer challenge.
pub fn bearerUnauthorized(allocator: std.mem.Allocator, body: []const u8, keep_alive: bool) ![]u8 {
    const connection = if (keep_alive) "keep-alive" else "close";
    return std.fmt.allocPrint(
        allocator,
        "HTTP/1.1 401 Unauthorized\r\ncontent-type: application/json\r\ncontent-length: {}\r\nwww-authenticate: Bearer\r\nconnection: {s}\r\n\r\n{s}",
        .{ body.len, connection, body },
    );
}

pub fn empty(allocator: std.mem.Allocator, status: u16, phrase: []const u8, keep_alive: bool) ![]u8 {
    const connection = if (keep_alive) "keep-alive" else "close";
    return std.fmt.allocPrint(
        allocator,
        "HTTP/1.1 {} {s}\r\nconnection: {s}\r\n\r\n",
        .{ status, phrase, connection },
    );
}
