const std = @import("std");
const linux = std.os.linux;
const sys = @import("kosmoy-gateway-platform").linux;
const types = @import("kosmoy-gateway-platform");

// A thin owner for one Linux epoll instance.
//
// This type encapsulates creating an epoll fd, registering, modifying and
// removing targets, waiting for readiness, and closing the instance. It holds no
// policy: the caller supplies the token value and the interest mask, because the
// connection state machine keeps the single source of truth for interest
// (ClientSession.epoll_interest). The shard retains its token scheme
// (LISTEN_TOKEN, EVENT_TOKEN, session_id) and the dispatch order in
// runUntilStopped.
//
// Only the owning shard thread may call these methods; the wrapper itself is
// not synchronized.
pub const Epoll = struct {
    fd: types.Fd = -1,

    pub fn init(flags: u32) !Epoll {
        return .{ .fd = try sys.epollCreate1(flags) };
    }

    pub fn deinit(self: *Epoll) void {
        if (self.fd >= 0) sys.close(self.fd);
        self.fd = -1;
    }

    pub fn add(self: *Epoll, target: types.Fd, token: u64, events: u32) !void {
        var event = linux.epoll_event{ .events = events, .data = .{ .u64 = token } };
        try sys.epollCtl(self.fd, .add, target, &event);
    }

    pub fn mod(self: *Epoll, target: types.Fd, token: u64, events: u32) !void {
        var event = linux.epoll_event{ .events = events, .data = .{ .u64 = token } };
        try sys.epollCtl(self.fd, .mod, target, &event);
    }

    pub fn del(self: *Epoll, target: types.Fd) void {
        // Closing the fd is the authoritative lifetime end. A best-effort delete
        // keeps the registrations tidy but its error is ignored, matching the
        // previous shard call site.
        sys.epollCtl(self.fd, .del, target, null) catch {};
    }

    pub fn wait(self: *Epoll, events: []linux.epoll_event, timeout: i32) !usize {
        return sys.epollWait(self.fd, events, timeout);
    }
};
