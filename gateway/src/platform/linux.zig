const std = @import("std");
const linux = std.os.linux;
pub const Fd = std.posix.fd_t;

// Thin Linux syscall wrappers.
//
// The rest of the code wants Zig errors, not raw errno values.  This file keeps
// that translation in one place and deliberately exposes only the syscalls the
// gateway uses.  It is Linux-specific by design: fewer abstraction layers on the
// hot path, easier to reason about exact epoll/eventfd behavior.
pub const Error = error{
    Again,
    Interrupted,
    SyscallFailed,
};
pub const AcceptError = Error || error{ Retry, DescriptorExhausted, ResourceExhausted };

pub const EpollOp = enum(u32) {
    // enum(u32) stores the exact integer Linux expects.  @intFromEnum(op) below
    // is therefore a zero-cost conversion to the syscall argument.
    add = linux.EPOLL.CTL_ADD,
    del = linux.EPOLL.CTL_DEL,
    mod = linux.EPOLL.CTL_MOD,
};

// Common errno mapping for syscalls using the default policy. A syscall wrapper
// calls this before interpreting its raw result; on success the switch falls
// through and the caller converts the raw value itself. accept4 keeps its own
// wider policy in acceptError.
fn errnoCheck(rc: usize) Error!void {
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .INTR => return error.Interrupted,
        .AGAIN => return error.Again,
        else => return error.SyscallFailed,
    }
}

pub fn ignoreSigPipe() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &action, null);
}

pub fn socket(domain: u32, socket_type: u32, protocol: u32) Error!Fd {
    const rc = linux.socket(domain, socket_type, protocol);
    try errnoCheck(rc);
    return @intCast(rc);
}

pub fn setSockOptInt(fd: Fd, level: i32, optname: u32, value: i32) Error!void {
    const bytes = std.mem.asBytes(&value);
    const rc = linux.setsockopt(fd, level, optname, bytes.ptr, bytes.len);
    try errnoCheck(rc);
}

pub fn bind(fd: Fd, addr: *const linux.sockaddr, len: linux.socklen_t) Error!void {
    const rc = linux.bind(fd, addr, len);
    try errnoCheck(rc);
}

pub fn listen(fd: Fd, backlog: u32) Error!void {
    const rc = linux.listen(fd, backlog);
    try errnoCheck(rc);
}

pub fn accept4(fd: Fd, flags: u32) AcceptError!Fd {
    const rc = linux.accept4(fd, null, null, flags);
    const code = linux.errno(rc);
    if (code == .SUCCESS) return @intCast(rc);
    return acceptError(code);
}

fn acceptError(code: @TypeOf(linux.errno(0))) AcceptError {
    return switch (code) {
        .INTR => error.Interrupted,
        .AGAIN => error.Again,
        // Linux can surface a pending network error from the new socket through
        // accept(2). The listener itself is still usable, so the shard should
        // yield and retry on a later readiness notification rather than shut down.
        .CONNABORTED, .NETDOWN, .PROTO, .NOPROTOOPT, .HOSTDOWN, .NONET, .HOSTUNREACH, .OPNOTSUPP, .NETUNREACH => error.Retry,
        // Process/system descriptor limits and kernel socket memory are
        // transient, process-wide shortages: the listener is intact and the
        // shard pauses accepting instead of failing.
        .MFILE, .NFILE => error.DescriptorExhausted,
        .NOBUFS, .NOMEM => error.ResourceExhausted,
        else => error.SyscallFailed,
    };
}

// Raise the soft RLIMIT_NOFILE to the hard limit and return the resulting soft
// limit (0 when it cannot be read). Container runtimes commonly start a
// process with a small soft limit and a much larger hard limit; every
// downstream client, provider connection and shard descriptor counts against
// the soft one. A failed raise keeps the current limit.
pub fn raiseDescriptorLimit() u64 {
    const limit = std.posix.getrlimit(.NOFILE) catch return 0;
    if (limit.cur >= limit.max) return limit.cur;
    std.posix.setrlimit(.NOFILE, .{ .cur = limit.max, .max = limit.max }) catch return limit.cur;
    return limit.max;
}

pub fn epollCreate1(flags: usize) Error!Fd {
    const rc = linux.epoll_create1(flags);
    try errnoCheck(rc);
    return @intCast(rc);
}

pub fn epollCtl(epoll_fd: Fd, op: EpollOp, fd: Fd, event: ?*linux.epoll_event) Error!void {
    const rc = linux.epoll_ctl(epoll_fd, @intFromEnum(op), fd, event);
    try errnoCheck(rc);
}

pub fn epollWait(epoll_fd: Fd, events: []linux.epoll_event, timeout: i32) Error!usize {
    const rc = linux.epoll_wait(epoll_fd, events.ptr, @intCast(events.len), timeout);
    try errnoCheck(rc);
    return rc;
}

pub fn eventfd(count: u32, flags: u32) Error!Fd {
    const rc = linux.eventfd(count, flags);
    try errnoCheck(rc);
    return @intCast(rc);
}

pub fn read(fd: Fd, buf: []u8) Error!usize {
    const rc = linux.read(fd, buf.ptr, buf.len);
    try errnoCheck(rc);
    return rc;
}

pub fn write(fd: Fd, bytes: []const u8) Error!usize {
    const rc = linux.write(fd, bytes.ptr, bytes.len);
    try errnoCheck(rc);
    // A zero-length write for nonempty input cannot be a complete transfer.
    if (rc == 0 and bytes.len != 0) return error.SyscallFailed;
    return rc;
}

pub fn writev(fd: Fd, vectors: []const std.posix.iovec_const) Error!usize {
    const rc = linux.writev(fd, vectors.ptr, vectors.len);
    try errnoCheck(rc);
    if (rc == 0 and vectors.len != 0) return error.SyscallFailed;
    return rc;
}

pub fn close(fd: Fd) void {
    _ = linux.close(fd);
}

// Wake an eventfd doorbell. Best effort: the queue is the state and the doorbell
// only notifies, so a failed write is intentionally ignored.
pub fn wake(fd: Fd) void {
    var value: u64 = 1;
    _ = write(fd, std.mem.asBytes(&value)) catch {};
}

// Drain one eventfd counter. Default counter mode consumes the complete count in
// a single read, so a second read would only pay for a guaranteed EAGAIN.
pub fn drainEventFd(fd: Fd) void {
    var value: u64 = 0;
    while (true) {
        _ = read(fd, std.mem.asBytes(&value)) catch |err| switch (err) {
            error.Again => return,
            error.Interrupted => continue,
            else => return,
        };
        return;
    }
}

// Monotonic nanoseconds since an arbitrary fixed origin. Used for write-idle
// deadlines and connection progress stamps. Raw clock_gettime is the only
// success path here; a failure indicates a broken kernel contract and panics.
pub fn monotonicNs() u64 {
    var now: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &now)) != .SUCCESS) @panic("CLOCK_MONOTONIC failed");
    return @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
}

test "accept errors preserve retry and descriptor exhaustion policy" {
    try std.testing.expectEqual(error.Interrupted, acceptError(.INTR));
    try std.testing.expectEqual(error.Again, acceptError(.AGAIN));
    try std.testing.expectEqual(error.Retry, acceptError(.CONNABORTED));
    try std.testing.expectEqual(error.Retry, acceptError(.NETDOWN));
    try std.testing.expectEqual(error.DescriptorExhausted, acceptError(.MFILE));
    try std.testing.expectEqual(error.DescriptorExhausted, acceptError(.NFILE));
    try std.testing.expectEqual(error.ResourceExhausted, acceptError(.NOBUFS));
    try std.testing.expectEqual(error.ResourceExhausted, acceptError(.NOMEM));
    try std.testing.expectEqual(error.SyscallFailed, acceptError(.BADF));
}

test "descriptor limit raise lifts the soft limit to the hard limit" {
    const original = try std.posix.getrlimit(.NOFILE);
    defer std.posix.setrlimit(.NOFILE, original) catch {};
    if (original.max == std.math.maxInt(@TypeOf(original.max))) return error.SkipZigTest;
    // Lowering the soft limit never invalidates descriptors already open.
    const lowered = @min(original.max, 256);
    try std.posix.setrlimit(.NOFILE, .{ .cur = lowered, .max = original.max });
    try std.testing.expectEqual(@as(u64, original.max), raiseDescriptorLimit());
    try std.testing.expectEqual(original.max, (try std.posix.getrlimit(.NOFILE)).cur);
    // Already at the hard limit: nothing to raise.
    try std.testing.expectEqual(@as(u64, original.max), raiseDescriptorLimit());
}

test "doorbell wake and drain round-trip" {
    const fd = try eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    defer close(fd);
    var buf: [8]u8 = undefined;
    try std.testing.expectError(error.Again, read(fd, &buf));
    wake(fd);
    wake(fd);
    drainEventFd(fd);
    try std.testing.expectError(error.Again, read(fd, &buf));
}
