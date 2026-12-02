const std = @import("std");
const messages = @import("messages.zig");
const response = @import("kosmoy-gateway-http").response;

// Frames upstream response events into downstream HTTP bytes. The response head
// grammar lives in http/response.zig; this module only translates the upstream
// event fields into that grammar. When the event carries an MCP session id
// (a borrow of the transfer slot's capture buffer), the `mcp-session-id` line
// is inserted into the head by COPYING the value; the borrow is NOT freed here.
pub fn buildBufferedHead(allocator: std.mem.Allocator, buffered: messages.BufferedResponse, keep_alive: bool) ![]u8 {
    const status: std.http.Status = @enumFromInt(buffered.status);
    const phrase = status.phrase() orelse "";
    if (!hasBodyFraming(buffered.status)) return buildUnframedHead(allocator, buffered.status, phrase, buffered.content_type, buffered.session_id, keep_alive);
    if (buffered.session_id) |session_id| {
        const connection = if (keep_alive) "keep-alive" else "close";
        return std.fmt.allocPrint(
            allocator,
            "HTTP/1.1 {} {s}\r\ncontent-type: {s}\r\ncontent-length: {}\r\nmcp-session-id: {s}\r\nconnection: {s}\r\n\r\n",
            .{ buffered.status, phrase, buffered.content_type.value(), buffered.body.len, session_id, connection },
        );
    }
    return response.buildHead(allocator, buffered.status, phrase, buffered.content_type.value(), buffered.body.len, keep_alive);
}

pub fn buildStreamingHead(allocator: std.mem.Allocator, head: messages.ResponseHead, keep_alive: bool) ![]u8 {
    const status: std.http.Status = @enumFromInt(head.status);
    const phrase = status.phrase() orelse "";
    if (!hasBodyFraming(head.status)) return buildUnframedHead(allocator, head.status, phrase, head.content_type, head.session_id, keep_alive);
    if (head.session_id) |session_id| {
        const connection = if (keep_alive) "keep-alive" else "close";
        if (head.chunked) {
            return std.fmt.allocPrint(
                allocator,
                "HTTP/1.1 {} {s}\r\ncontent-type: {s}\r\ntransfer-encoding: chunked\r\nmcp-session-id: {s}\r\nconnection: {s}\r\n\r\n",
                .{ head.status, phrase, head.content_type.value(), session_id, connection },
            );
        }
        return std.fmt.allocPrint(
            allocator,
            "HTTP/1.1 {} {s}\r\ncontent-type: {s}\r\ncontent-length: 0\r\nmcp-session-id: {s}\r\nconnection: {s}\r\n\r\n",
            .{ head.status, phrase, head.content_type.value(), session_id, connection },
        );
    }
    return response.buildHead(allocator, head.status, phrase, head.content_type.value(), if (head.chunked) null else 0, keep_alive);
}

// RFC 9110 sections 8.6 and 15.3.5: a 1xx or 204 response must not carry
// Content-Length, and a 304 may carry only the length a 200 would have had,
// which the gateway does not know. Their heads therefore carry neither
// Content-Length nor Transfer-Encoding; the status alone ends the message.
// A 205 keeps `content-length: 0`.
fn hasBodyFraming(status: u16) bool {
    return status >= 200 and status != 204 and status != 304;
}

fn buildUnframedHead(allocator: std.mem.Allocator, status: u16, phrase: []const u8, content_type: messages.ContentType, session_id: ?[]const u8, keep_alive: bool) ![]u8 {
    const connection = if (keep_alive) "keep-alive" else "close";
    if (session_id) |value| {
        return std.fmt.allocPrint(
            allocator,
            "HTTP/1.1 {} {s}\r\ncontent-type: {s}\r\nmcp-session-id: {s}\r\nconnection: {s}\r\n\r\n",
            .{ status, phrase, content_type.value(), value, connection },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "HTTP/1.1 {} {s}\r\ncontent-type: {s}\r\nconnection: {s}\r\n\r\n",
        .{ status, phrase, content_type.value(), connection },
    );
}

pub fn finalChunk(allocator: std.mem.Allocator) ![]u8 {
    return allocator.dupe(u8, "0\r\n\r\n");
}
