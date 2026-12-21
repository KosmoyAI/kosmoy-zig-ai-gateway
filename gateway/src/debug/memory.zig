const std = @import("std");
const linux = std.os.linux;

// Development memory observability.
//
// Two independent mechanisms live here:
//
// 1. A counting allocator wrapper (`Tracking`) that records live bytes,
//    live allocation count, peak live bytes, and cumulative alloc/freed totals
//    without changing allocation behavior. The executable installs it around
//    `std.heap.smp_allocator` when `Config.track_allocations` is enabled.
// 2. Linux `/proc/self/{statm,status}` readers that report what the OS says the
//    process currently holds (pages, RSS, heap data, main-stack, peak RSS).
//
// The two answer different questions: the wrapper reports what this program has
// asked to keep alive; /proc reports what the kernel is carrying, including
// smp_allocator's retained bins, libcurl's internal mallocs, and thread stacks.
//
// The debug endpoint is the only consumer of these counters and readers. It
// returns process-local numbers only; it never exposes provider credentials,
// catalog contents, request bytes, or configuration values.

pub const Stats = struct {
    live_bytes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    live_allocs: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    peak_bytes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    total_allocated: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    total_freed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
};

pub const Tracking = struct {
    underlying: std.mem.Allocator,
    stats: Stats = .{},

    pub fn init(underlying: std.mem.Allocator) Tracking {
        return .{ .underlying = underlying };
    }

    pub fn allocator(self: *Tracking) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Tracking = @ptrCast(@alignCast(ctx));
        const ptr = self.underlying.rawAlloc(len, alignment, ra) orelse return null;
        const stats = &self.stats;
        adjustLive(self, len);
        _ = stats.live_allocs.fetchAdd(1, .seq_cst);
        _ = stats.total_allocated.fetchAdd(len, .seq_cst);
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Tracking = @ptrCast(@alignCast(ctx));
        if (!self.underlying.rawResize(memory, alignment, new_len, ra)) return false;
        adjustLive(self, new_len -% memory.len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Tracking = @ptrCast(@alignCast(ctx));
        const ptr = self.underlying.rawRemap(memory, alignment, new_len, ra) orelse return null;
        adjustLive(self, new_len -% memory.len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Tracking = @ptrCast(@alignCast(ctx));
        self.underlying.rawFree(memory, alignment, ra);
        const stats = &self.stats;
        _ = stats.live_bytes.fetchSub(memory.len, .seq_cst);
        _ = stats.live_allocs.fetchSub(1, .seq_cst);
        _ = stats.total_freed.fetchAdd(memory.len, .seq_cst);
    }

    // Add a signed-sized delta (a shrink arrives as wrapped modular usize) to the
    // live-byte counter and raise the peak watermark whenever the new live total
    // exceeds it.
    fn adjustLive(self: *Tracking, delta: usize) void {
        const stats = &self.stats;
        const live = stats.live_bytes.fetchAdd(delta, .seq_cst) +% delta;
        var peak = stats.peak_bytes.load(.seq_cst);
        while (peak < live) {
            peak = stats.peak_bytes.cmpxchgWeak(peak, live, .seq_cst, .seq_cst) orelse break;
        }
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };
};

/// The executable's tracker. It wraps `std.heap.smp_allocator` and its address is
/// process-lifetime stable, so `tracker.allocator()` may be stored anywhere.
pub var tracker: Tracking = .{ .underlying = std.heap.smp_allocator };

/// Mirrors `Config.track_allocations`. The debug endpoint serves its full 200
/// response only while this is true; otherwise the route returns the same 404 as
/// an unknown path. Set once by `main` before any serving thread starts.
pub var enabled: bool = false;

pub const ProcessInfo = struct {
    vm_size_pages: usize,
    resident_pages: usize,
    shared_pages: usize,
    text_pages: usize,
    lib_pages: usize,
    data_pages: usize,
    vm_rss_kb: usize,
    vm_hwm_kb: usize,
    vm_data_kb: usize,
    vm_stk_kb: usize,
    threads: usize,
};

pub const Snapshot = struct {
    tracking_enabled: bool,
    live_bytes: usize,
    live_allocs: usize,
    peak_bytes: usize,
    total_allocated: usize,
    total_freed: usize,
    process: ?ProcessInfo,
};

pub fn snapshot() Snapshot {
    const stats = &tracker.stats;
    return .{
        .tracking_enabled = enabled,
        .live_bytes = stats.live_bytes.load(.seq_cst),
        .live_allocs = stats.live_allocs.load(.seq_cst),
        .peak_bytes = stats.peak_bytes.load(.seq_cst),
        .total_allocated = stats.total_allocated.load(.seq_cst),
        .total_freed = stats.total_freed.load(.seq_cst),
        .process = readProcess(),
    };
}

pub fn renderJson(allocator: std.mem.Allocator) ![]u8 {
    const snap = snapshot();
    if (snap.process) |p| {
        return std.fmt.allocPrint(
            allocator,
            "{{\"tracking\":{{\"enabled\":{s},\"live_bytes\":{d},\"live_allocs\":{d},\"peak_bytes\":{d},\"total_allocated\":{d},\"total_freed\":{d}}},\"process\":{{\"vm_size_pages\":{d},\"resident_pages\":{d},\"data_pages\":{d},\"vm_rss_kb\":{d},\"vm_hwm_kb\":{d},\"vm_data_kb\":{d},\"vm_stk_kb\":{d},\"threads\":{d}}}}}",
            .{
                if (snap.tracking_enabled) "true" else "false",
                snap.live_bytes,
                snap.live_allocs,
                snap.peak_bytes,
                snap.total_allocated,
                snap.total_freed,
                p.vm_size_pages,
                p.resident_pages,
                p.data_pages,
                p.vm_rss_kb,
                p.vm_hwm_kb,
                p.vm_data_kb,
                p.vm_stk_kb,
                p.threads,
            },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "{{\"tracking\":{{\"enabled\":{s},\"live_bytes\":{d},\"live_allocs\":{d},\"peak_bytes\":{d},\"total_allocated\":{d},\"total_freed\":{d}}},\"process\":null}}",
        .{
            if (snap.tracking_enabled) "true" else "false",
            snap.live_bytes,
            snap.live_allocs,
            snap.peak_bytes,
            snap.total_allocated,
            snap.total_freed,
        },
    );
}

const statm_buffer_bytes = 4096;

fn readProcess() ?ProcessInfo {
    var statm_buf: [statm_buffer_bytes]u8 = undefined;
    const statm_contents = readProcFile("/proc/self/statm", &statm_buf) orelse return null;
    const statm = parseStatm(statm_contents) orelse return null;

    var status_buf: [statm_buffer_bytes]u8 = undefined;
    const status_contents = readProcFile("/proc/self/status", &status_buf) orelse return null;

    const vm_rss_kb = parseStatusValue(status_contents, "VmRSS:") orelse return null;
    const vm_hwm_kb = parseStatusValue(status_contents, "VmHWM:") orelse return null;
    const vm_data_kb = parseStatusValue(status_contents, "VmData:") orelse return null;
    const vm_stk_kb = parseStatusValue(status_contents, "VmStk:") orelse return null;
    const threads = parseStatusValue(status_contents, "Threads:") orelse return null;

    return .{
        .vm_size_pages = statm.size,
        .resident_pages = statm.resident,
        .shared_pages = statm.shared,
        .text_pages = statm.text,
        .lib_pages = statm.lib,
        .data_pages = statm.data,
        .vm_rss_kb = vm_rss_kb,
        .vm_hwm_kb = vm_hwm_kb,
        .vm_data_kb = vm_data_kb,
        .vm_stk_kb = vm_stk_kb,
        .threads = threads,
    };
}

fn readProcFile(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    // Raw Linux syscalls keep this module independent of the std.Io file API and
    // match the project's Linux-first stance. Callers pass sentinel-terminated
    // /proc/self literals.
    const fd = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    const n = linux.read(@intCast(fd), buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return buf[0..n];
}

const Statm = struct {
    size: usize,
    resident: usize,
    shared: usize,
    text: usize,
    lib: usize,
    data: usize,
    dt: usize,
};

fn parseStatm(contents: []const u8) ?Statm {
    var values: [7]usize = undefined;
    var i: usize = 0;
    var it = std.mem.tokenizeAny(u8, contents, " \t\r\n");
    while (it.next()) |token| {
        if (i >= values.len) return null;
        values[i] = std.fmt.parseUnsigned(usize, token, 10) catch return null;
        i += 1;
    }
    if (i != values.len) return null;
    return .{
        .size = values[0],
        .resident = values[1],
        .shared = values[2],
        .text = values[3],
        .lib = values[4],
        .data = values[5],
        .dt = values[6],
    };
}

/// Returns the first unsigned number in the line whose prefix matches `key`
/// (which includes the colon). Works for both plain counts like `Threads: 4` and
/// sized values like `VmRSS:  2944 kB`.
fn parseStatusValue(contents: []const u8, key: []const u8) ?usize {
    var it = std.mem.splitScalar(u8, contents, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, key)) {
            const after_colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
            var tokens = std.mem.tokenizeAny(u8, line[after_colon + 1 ..], " \t");
            const number = tokens.next() orelse return null;
            return std.fmt.parseUnsigned(usize, number, 10) catch null;
        }
    }
    return null;
}

test "tracking allocator counts live bytes and peak" {
    var tracking = Tracking.init(std.testing.allocator);
    const allocator = tracking.allocator();
    const stats = &tracking.stats;

    const first = try allocator.alloc(u8, 128);
    try std.testing.expectEqual(@as(usize, 128), stats.live_bytes.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), stats.live_allocs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 128), stats.peak_bytes.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 128), stats.total_allocated.load(.seq_cst));

    const second = try allocator.alloc(u8, 64);
    try std.testing.expectEqual(@as(usize, 192), stats.live_bytes.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), stats.live_allocs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 192), stats.peak_bytes.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 192), stats.total_allocated.load(.seq_cst));

    allocator.free(second);
    try std.testing.expectEqual(@as(usize, 128), stats.live_bytes.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), stats.live_allocs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 64), stats.total_freed.load(.seq_cst));

    allocator.free(first);
    try std.testing.expectEqual(@as(usize, 0), stats.live_bytes.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), stats.live_allocs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 192), stats.total_freed.load(.seq_cst));
}

test "tracking allocator adjusts live bytes on resize and remap" {
    // A fixed-buffer underlying supports in-place shrink and growth deterministically,
    // unlike std.testing.allocator, which only resizes within one size class.
    var backing: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    var tracking = Tracking.init(fba.allocator());
    const allocator = tracking.allocator();
    const stats = &tracking.stats;

    var slice = try allocator.alloc(u8, 128);
    try std.testing.expectEqual(@as(usize, 128), stats.live_bytes.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 128), stats.peak_bytes.load(.seq_cst));

    try std.testing.expect(allocator.resize(slice, 64));
    // resize does not update the caller's slice length; the caller must re-slice.
    slice = slice[0..64];
    try std.testing.expectEqual(@as(usize, 64), stats.live_bytes.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 128), stats.peak_bytes.load(.seq_cst));

    slice = try allocator.realloc(slice, 256);
    try std.testing.expectEqual(@as(usize, 256), stats.live_bytes.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 256), stats.peak_bytes.load(.seq_cst));

    allocator.free(slice);
    try std.testing.expectEqual(@as(usize, 0), stats.live_bytes.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), stats.live_allocs.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 256), stats.total_freed.load(.seq_cst));
}

test "process snapshot reads statm and status on Linux" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const proc = readProcess() orelse return error.UnexpectedMissingProc;
    try std.testing.expect(proc.vm_size_pages > 0);
    try std.testing.expect(proc.resident_pages > 0);
    try std.testing.expect(proc.threads >= 1);
    try std.testing.expect(proc.data_pages > 0);
}
