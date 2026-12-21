const std = @import("std");
const linux = std.os.linux;

// Raw IPv4 address passed directly to bind(2).
//
// The struct stores the Linux sockaddr shape because the server is intentionally
// Linux-first.  If IPv6 is added later, this should likely become a tagged union
// over sockaddr.in and sockaddr.in6.
pub const SocketAddress = struct {
    addr: linux.sockaddr.in,
    len: linux.socklen_t,

    pub fn anyIpv4(port: u16) SocketAddress {
        return .{
            .addr = .{
                .family = linux.AF.INET,
                // Network protocols use big-endian byte order.  Zig makes that
                // conversion explicit instead of hiding it in a htons() macro.
                .port = std.mem.nativeToBig(u16, port),
                .addr = 0,
            },
            .len = @sizeOf(linux.sockaddr.in),
        };
    }

    pub fn loopbackIpv4(port: u16) SocketAddress {
        return .{
            .addr = .{
                .family = linux.AF.INET,
                .port = std.mem.nativeToBig(u16, port),
                .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
                .zero = [_]u8{0} ** 8,
            },
            .len = @sizeOf(linux.sockaddr.in),
        };
    }
};
