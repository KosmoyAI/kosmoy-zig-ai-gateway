pub const c = @cImport({
    @cInclude("curl/curl.h");
});

var global_lock: std.atomic.Value(bool) = .init(false);
var global_users: usize = 0;

pub fn acquireGlobal() !void {
    lockGlobal();
    defer unlockGlobal();
    if (global_users == 0 and c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlGlobalInitFailed;
    global_users += 1;
}

pub fn releaseGlobal() void {
    lockGlobal();
    defer unlockGlobal();
    std.debug.assert(global_users > 0);
    global_users -= 1;
    if (global_users == 0) c.curl_global_cleanup();
}

fn lockGlobal() void {
    while (global_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn unlockGlobal() void {
    global_lock.store(false, .release);
}

pub fn version() []const u8 {
    return std.mem.span(c.curl_version());
}

const std = @import("std");

test "libcurl is available" {
    try std.testing.expect(version().len != 0);
}
