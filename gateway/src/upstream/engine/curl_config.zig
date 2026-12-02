const std = @import("std");
const curl = @import("../curl.zig");
const c = curl.c;

// libcurl option and return-code helpers shared by the transfer lifecycle and
// the CURLM orchestration. No request state lives here.

pub fn easyCheck(code: c.CURLcode) !void {
    if (code != c.CURLE_OK) return error.CurlEasyFailed;
}

// Clear a request-varying easy option back to its default. Returns false when
// the reset itself failed, forcing the caller to destroy the slot instead of
// pooling an unknown state.
pub fn clearOption(easy: *c.CURL, option: c.CURLoption, value: anytype) bool {
    return c.curl_easy_setopt(easy, option, value) == c.CURLE_OK;
}

// Append one header line to a curl_slist. curl_slist_append returns null
// without consuming the old list, so the previous head stays reachable and the
// caller's errdefer can release a prefix.
pub fn appendHeader(headers: *?*c.curl_slist, value: [*:0]const u8) !void {
    headers.* = c.curl_slist_append(headers.*, value) orelse return error.OutOfMemory;
}

pub fn multiCheck(code: c.CURLMcode) !void {
    if (code != c.CURLM_OK) return error.CurlMultiFailed;
}
