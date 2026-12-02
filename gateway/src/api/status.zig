const std = @import("std");
const http = @import("kosmoy-gateway-http");

const status_ok_keep_alive = "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 15\r\nconnection: keep-alive\r\n\r\n{\"status\":\"ok\"}";
const status_ok_close = "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 15\r\nconnection: close\r\n\r\n{\"status\":\"ok\"}";
const not_found_keep_alive = "HTTP/1.1 404 Not Found\r\ncontent-type: application/json\r\ncontent-length: 21\r\nconnection: keep-alive\r\n\r\n{\"error\":\"not found\"}";
const not_found_close = "HTTP/1.1 404 Not Found\r\ncontent-type: application/json\r\ncontent-length: 21\r\nconnection: close\r\n\r\n{\"error\":\"not found\"}";

pub fn ok(allocator: std.mem.Allocator, request: http.Request, keep_alive: bool) ![]u8 {
    _ = request;
    return allocator.dupe(u8, if (keep_alive) status_ok_keep_alive else status_ok_close);
}

pub fn notFound(allocator: std.mem.Allocator, keep_alive: bool) ![]u8 {
    return allocator.dupe(u8, if (keep_alive) not_found_keep_alive else not_found_close);
}
