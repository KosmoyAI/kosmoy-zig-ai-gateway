const request_impl = @import("request.zig");
pub const response = @import("response.zig");

// This scanner extracts and rewrites selected routing fields. It is not a
// general JSON parser, so its name keeps that narrower contract visible.
pub const routing_json = @import("json.zig");

pub const max_header_bytes = request_impl.max_header_bytes;
pub const max_body_bytes = request_impl.max_body_bytes;
pub const max_request_bytes = request_impl.max_request_bytes;

pub const Error = request_impl.Error;
pub const Request = request_impl.Request;
pub const ParsedRequest = request_impl.ParsedRequest;
pub const ParsedHead = request_impl.ParsedHead;
pub const Header = request_impl.Header;
pub const HeaderIterator = request_impl.HeaderIterator;

pub const parseRequest = request_impl.parseRequest;
pub const parse = request_impl.parse;
pub const parseHead = request_impl.parseHead;

test {
    _ = request_impl;
    _ = response;
    _ = routing_json;
}
