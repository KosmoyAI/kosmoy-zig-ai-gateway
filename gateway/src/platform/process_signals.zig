const std = @import("std");

// Process-lifetime startup guard for synchronous SIGINT/SIGTERM handling.
// Block before creating any thread; every later thread inherits this mask and
// ProcessSignalMonitor consumes the signals through signalfd.
pub const TerminationSignalMask = struct {
    previous_mask: std.posix.sigset_t,
    active: bool = true,

    pub fn block() TerminationSignalMask {
        const mask = terminationSet();
        var previous_mask: std.posix.sigset_t = undefined;
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &mask, &previous_mask);
        return .{ .previous_mask = previous_mask };
    }

    pub fn requireForThreadCreation(self: *const TerminationSignalMask) !void {
        if (!self.active or !terminationSignalsBlocked()) return error.TerminationSignalsNotBlocked;
    }

    pub fn deinit(self: *TerminationSignalMask) void {
        if (!self.active) return;
        std.posix.sigprocmask(std.posix.SIG.SETMASK, &self.previous_mask, null);
        self.active = false;
    }
};

pub fn terminationSet() std.posix.sigset_t {
    var mask = std.posix.sigemptyset();
    std.posix.sigaddset(&mask, .INT);
    std.posix.sigaddset(&mask, .TERM);
    return mask;
}

pub fn terminationSignalsBlocked() bool {
    var current: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, null, &current);
    return std.posix.sigismember(&current, .INT) and std.posix.sigismember(&current, .TERM);
}

test "startup termination mask is inherited by early threads" {
    var mask_before: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, null, &mask_before);
    var guard = TerminationSignalMask.block();
    var owns_guard = true;
    defer if (owns_guard) guard.deinit();
    try guard.requireForThreadCreation();

    var inherited: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(result: *std.atomic.Value(bool)) void {
            result.store(terminationSignalsBlocked(), .release);
        }
    }.run, .{&inherited});
    thread.join();
    try std.testing.expect(inherited.load(.acquire));

    guard.deinit();
    owns_guard = false;
    var mask_after: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, null, &mask_after);
    try std.testing.expectEqual(std.posix.sigismember(&mask_before, .INT), std.posix.sigismember(&mask_after, .INT));
    try std.testing.expectEqual(std.posix.sigismember(&mask_before, .TERM), std.posix.sigismember(&mask_after, .TERM));
}

test "thread creation gate rejects an inactive startup mask" {
    var guard = TerminationSignalMask.block();
    guard.deinit();
    try std.testing.expectError(error.TerminationSignalsNotBlocked, guard.requireForThreadCreation());
}
