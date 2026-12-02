const std = @import("std");
const curl = @import("../curl.zig");
const messages = @import("../messages.zig");
const c = curl.c;
const transfer_mod = @import("transfer.zig");
const UpstreamTransfer = transfer_mod.UpstreamTransfer;

// libcurl callback handling for a transfer slot: response head parsing, body
// streaming with credit/backpressure, and the buffered-response budget. Every
// callback runs on the owning shard thread with the slot as userdata.

pub fn headerCallback(data: [*c]u8, size: usize, count: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const transfer: *UpstreamTransfer = @ptrCast(@alignCast(userdata orelse return 0));
    if (transfer.cancel_requested) return 0;
    const length = std.math.mul(usize, size, count) catch return 0;
    const line = data[0..length];

    if (std.mem.startsWith(u8, line, "HTTP/")) {
        transfer.status = parseStatus(line) orelse 0;
        transfer.content_type = .octet_stream;
        transfer.headers_complete = false;
    } else if (std.ascii.startsWithIgnoreCase(line, "content-type:")) {
        const value = std.mem.trim(u8, line["content-type:".len..], " \t\r\n");
        if (std.ascii.startsWithIgnoreCase(value, "application/json")) {
            transfer.content_type = .application_json;
        } else if (std.ascii.startsWithIgnoreCase(value, "text/event-stream")) {
            transfer.content_type = .event_stream;
        }
    } else if (std.ascii.startsWithIgnoreCase(line, "mcp-session-id:")) {
        // Copy into the lazy sidecar's capture buffer (bounded like the
        // request-side MCP header); the response event borrows this buffer, so
        // no per-response heap allocation happens here. A later occurrence
        // overwrites the buffer (last wins), matching the previous replace.
        // Opaque session identifiers must never be changed by truncation. Only
        // MCP requests hold a sidecar; chat/messages transfers never capture.
        // The value is copied into the downstream head, so anything outside
        // the MCP session-id alphabet (visible ASCII) fails the transfer
        // instead of reaching the client; an empty value is ignored.
        if (transfer.sidecar) |sidecar| {
            const value = std.mem.trim(u8, line["mcp-session-id:".len..], " \t\r\n");
            if (value.len > sidecar.session_id_buffer.len) {
                transfer.callback_error = error.ResponseTooLarge;
                return 0;
            }
            if (!validSessionId(value)) {
                transfer.callback_error = error.InvalidUpstreamHeader;
                return 0;
            }
            if (value.len == 0) return length;
            @memcpy(sidecar.session_id_buffer[0..value.len], value);
            transfer.session_id_header = sidecar.session_id_buffer[0..value.len];
        }
    } else if (isHeaderBlockEnd(line) and transfer.status >= 200) {
        transfer.headers_complete = true;
    }
    return length;
}

// The MCP Streamable HTTP transport requires a session id to consist only of
// visible ASCII characters (0x21 to 0x7E).
fn validSessionId(value: []const u8) bool {
    for (value) |byte| {
        if (byte < 0x21 or byte > 0x7e) return false;
    }
    return true;
}

// The empty line that ends a header block. libcurl accepts a bare LF line
// terminator from the provider (RFC 9112 section 2.2 permits recipients to),
// and passes the line through as received.
fn isHeaderBlockEnd(line: []const u8) bool {
    return std.mem.eql(u8, line, "\r\n") or std.mem.eql(u8, line, "\n");
}

pub fn parseStatus(line: []const u8) ?u16 {
    const first_space = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const rest = line[first_space + 1 ..];
    if (rest.len < 3) return null;
    if (rest.len > 3 and rest[3] != ' ' and rest[3] != '\r' and rest[3] != '\n') return null;
    return std.fmt.parseUnsigned(u16, rest[0..3], 10) catch null;
}

pub fn writeCallback(data: [*c]u8, size: usize, count: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const transfer: *UpstreamTransfer = @ptrCast(@alignCast(userdata orelse return 0));
    if (transfer.cancel_requested) return 0;
    const length = std.math.mul(usize, size, count) catch {
        transfer.callback_error = error.ResponseTooLarge;
        return 0;
    };
    if (length == 0) return 0;
    if (length > messages.max_response_bytes - transfer.total_bytes) {
        transfer.callback_error = error.ResponseTooLarge;
        return 0;
    }
    if (!bodyAllowed(transfer.status)) {
        transfer.total_bytes += length;
        return length;
    }
    if (!transfer.prepared.?.operation.streaming()) {
        transfer.reserveBufferedCapacity(transfer.buffered_body.items.len + length) catch |err| {
            transfer.callback_error = err;
            return 0;
        };
        transfer.buffered_body.appendSlice(transfer.allocator, data[0..length]) catch |err| {
            transfer.callback_error = err;
            return 0;
        };
        transfer.total_bytes += length;
        return length;
    }
    // A streaming operation that receives an error status gets the provider's
    // buffered error body instead of an artificial SSE stream (matching real
    // OpenAI/Anthropic behavior). The bounded buffer lets the terminal path
    // classify definitive quota exhaustion for streaming requests too.
    if (transfer.status >= 400) {
        transfer.reserveBufferedCapacity(transfer.buffered_body.items.len + length) catch |err| {
            transfer.callback_error = err;
            return 0;
        };
        transfer.buffered_body.appendSlice(transfer.allocator, data[0..length]) catch |err| {
            transfer.callback_error = err;
            return 0;
        };
        transfer.total_bytes += length;
        return length;
    }
    if (length > messages.max_chunk_bytes) {
        transfer.callback_error = error.ResponseTooLarge;
        return 0;
    }
    if (transfer.credit < length or transfer.inflight_chunks >= messages.max_inflight_chunks) {
        transfer.paused = true;
        return c.CURL_WRITEFUNC_PAUSE;
    }

    // Capture before any downstream callback can fail or cancel the transfer.
    // Provider bytes are complete at callback entry even when delivery is not.
    transfer.usage_sse.push(transfer.allocator, data[0..length], transfer.prepared.?.upstream_protocol);

    transfer.emitHead() catch |err| {
        transfer.callback_error = err;
        return 0;
    };
    if (transfer.cancel_requested) return 0;
    const owned = transfer.allocator.dupe(u8, data[0..length]) catch |err| {
        transfer.callback_error = err;
        return 0;
    };
    transfer.emitEvent(.{ .data = owned }, null) catch {
        transfer.allocator.free(owned);
        transfer.callback_error = error.EventDeliveryFailed;
        return 0;
    };
    if (transfer.cancel_requested) return 0;
    transfer.credit -= length;
    transfer.inflight_chunks += 1;
    transfer.stream_chunks += 1;
    transfer.total_bytes += length;
    return length;
}

pub fn bodyAllowed(status: u16) bool {
    return status != 204 and status != 205 and status != 304;
}

pub const SListSnapshot = struct {
    lines: [8][]const u8 = undefined,
    count: usize = 0,
};

pub fn slistLines(head: ?*c.curl_slist) SListSnapshot {
    var snapshot: SListSnapshot = .{};
    var node = head;
    while (node) |current| : (node = current.next) {
        snapshot.lines[snapshot.count] = std.mem.span(current.data);
        snapshot.count += 1;
    }
    return snapshot;
}
