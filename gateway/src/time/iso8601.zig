const std = @import("std");

// Time and money-unit helpers.
//
// ISO-8601: `formatIsoMicros` renders epoch microseconds as the UTC text the
// usage publisher sends as `requested_at`; `parseIso8601Micros` is its strict
// inverse for `YYYY-MM-DDTHH:MM:SS[.fraction][Z|±HH:MM]` (a missing zone
// designator is UTC) and rejects every other shape.
//
// Micros-per-1M: a fixed-point integer price unit (`usd_per_1m x 1_000_000`)
// with six fraction digits, parsed from and rendered to decimal text without
// floats.

pub const micros_per_1m: u64 = 1_000_000;
const us_per_s: i64 = 1_000_000;

// Parse `YYYY-MM-DDTHH:MM:SS[.fraction][Z|±HH:MM]` into microseconds since the
// Unix epoch. A missing zone designator is treated as UTC. Returns null for any
// other shape or an out-of-range field.
pub fn parseIso8601Micros(value: []const u8) ?i64 {
    if (value.len < 19) return null;
    const year = std.fmt.parseInt(i64, value[0..4], 10) catch return null;
    if (value[4] != '-') return null;
    const month = std.fmt.parseInt(u8, value[5..7], 10) catch return null;
    if (value[7] != '-') return null;
    const day = std.fmt.parseInt(u8, value[8..10], 10) catch return null;
    if (value[10] != 'T') return null;
    const hour = std.fmt.parseInt(u8, value[11..13], 10) catch return null;
    if (value[13] != ':') return null;
    const minute = std.fmt.parseInt(u8, value[14..16], 10) catch return null;
    if (value[16] != ':') return null;
    const second = std.fmt.parseInt(u8, value[17..19], 10) catch return null;
    if (month < 1 or month > 12) return null;
    if (day < 1 or day > daysInMonth(year, month)) return null;
    if (hour > 23 or minute > 59 or second > 59) return null;

    var pos: usize = 19;
    var fraction_us: i64 = 0;
    if (pos < value.len and value[pos] == '.') {
        pos += 1;
        const start = pos;
        while (pos < value.len and std.ascii.isDigit(value[pos])) pos += 1;
        const digits = pos - start;
        if (digits == 0 or digits > 9) return null;
        const fraction = std.fmt.parseInt(i64, value[start..pos], 10) catch return null;
        if (digits < 6) {
            fraction_us = fraction * std.math.pow(i64, 10, @intCast(6 - digits));
        } else if (digits > 6) {
            fraction_us = @divTrunc(fraction, std.math.pow(i64, 10, @intCast(digits - 6)));
        } else {
            fraction_us = fraction;
        }
    }

    var offset_seconds: i64 = 0;
    if (pos < value.len) {
        if (value[pos] == 'Z') {
            pos += 1;
        } else if (value[pos] == '+' or value[pos] == '-') {
            const sign: i64 = if (value[pos] == '-') -1 else 1;
            if (pos + 6 > value.len or value[pos + 3] != ':') return null;
            const offset_hour = std.fmt.parseInt(u8, value[pos + 1 .. pos + 3], 10) catch return null;
            const offset_minute = std.fmt.parseInt(u8, value[pos + 4 .. pos + 6], 10) catch return null;
            if (offset_hour > 14 or offset_minute > 59) return null;
            offset_seconds = sign * (@as(i64, offset_hour) * 3600 + @as(i64, offset_minute) * 60);
            pos += 6;
        } else {
            return null;
        }
    }
    if (pos != value.len) return null;

    const days = daysFromCivil(year, month, day);
    return days * 86_400 * us_per_s +
        @as(i64, hour) * 3600 * us_per_s +
        @as(i64, minute) * 60 * us_per_s +
        @as(i64, second) * us_per_s +
        fraction_us -
        offset_seconds * us_per_s;
}

// Format epoch microseconds as `YYYY-MM-DDTHH:MM:SS.mmmZ` (millisecond
// precision).
pub fn formatIsoMicros(allocator: std.mem.Allocator, micros: i64) ![]u8 {
    const days = @divFloor(micros, 86_400 * us_per_s);
    const rem = micros - days * 86_400 * us_per_s;
    const hour = @divTrunc(rem, 3600 * us_per_s);
    const rem2 = rem - hour * 3600 * us_per_s;
    const minute = @divTrunc(rem2, 60 * us_per_s);
    const rem3 = rem2 - minute * 60 * us_per_s;
    const second = @divTrunc(rem3, us_per_s);
    const millis = @divTrunc(rem3 - second * us_per_s, 1000);
    const civil = civilFromDays(days);
    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        @as(u64, @intCast(civil.year)),
        @as(u64, civil.month),
        @as(u64, civil.day),
        @as(u64, @intCast(hour)),
        @as(u64, @intCast(minute)),
        @as(u64, @intCast(second)),
        @as(u64, @intCast(millis)),
    });
}

// Parse a fixed-point dollars-per-1M decimal text (e.g. `"3.000000"`) into
// integer micros-per-1M (`3_000_000`). Rejects a leading `-` and accepts an
// optional `+`, at most 999,999 whole dollars, and up to 6 fraction digits
// (extra digits are rejected rather than silently truncated, so no value loses
// precision here). No float.
pub fn parseMicrosPer1m(value: []const u8) ?u64 {
    if (value.len == 0) return null;
    var pos: usize = 0;
    if (value[pos] == '-') return null;
    if (value[pos] == '+') pos += 1;
    const int_start = pos;
    while (pos < value.len and std.ascii.isDigit(value[pos])) pos += 1;
    const int_digits = pos - int_start;
    if (int_digits == 0 or int_digits > 12) return null;
    const whole: u128 = std.fmt.parseInt(u128, value[int_start..pos], 10) catch return null;
    if (whole > 999_999) return null;

    var fraction: u64 = 0;
    if (pos < value.len) {
        if (value[pos] != '.') return null;
        pos += 1;
        const frac_start = pos;
        while (pos < value.len and std.ascii.isDigit(value[pos])) pos += 1;
        const frac_digits = pos - frac_start;
        if (frac_digits == 0 or frac_digits > 6) return null;
        fraction = std.fmt.parseInt(u64, value[frac_start..pos], 10) catch return null;
        if (frac_digits < 6) fraction *= std.math.pow(u64, 10, @intCast(6 - frac_digits));
    }
    if (pos != value.len) return null;

    const result = whole * micros_per_1m + fraction;
    if (result > std.math.maxInt(u64)) return null;
    return @intCast(result);
}

// Render integer micros-per-1M as a fixed-point dollars-per-1M decimal string
// with exactly six fraction digits (e.g. `3_000_000` -> `"3.000000"`). The
// caller owns the returned slice.
pub fn formatMicrosPer1m(allocator: std.mem.Allocator, micros: u64) ![]u8 {
    const whole = micros / micros_per_1m;
    const fraction = micros % micros_per_1m;
    return std.fmt.allocPrint(allocator, "{d}.{d:0>6}", .{ whole, fraction });
}

// Convert integer micros-per-1M to a JSON-friendly f64 dollars-per-1M. Exact
// for every value `parseMicrosPer1m` accepts (at most 999_999_999_999 micros,
// far below 2^53).
pub fn microsToUsd(micros: u64) f64 {
    return @as(f64, @floatFromInt(micros)) / @as(f64, @floatFromInt(micros_per_1m));
}

fn daysInMonth(year: i64, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 0,
    };
}

fn isLeapYear(year: i64) bool {
    return (@rem(year, 4) == 0 and @rem(year, 100) != 0) or @rem(year, 400) == 0;
}

// Howard Hinnant's days_from_civil: days since 1970-01-01.
fn daysFromCivil(year_in: i64, month: u8, day: u8) i64 {
    const year = if (month <= 2) year_in - 1 else year_in;
    const era = @divFloor(year, 400);
    const yoe = year - era * 400;
    const mp: i64 = if (month > 2) @as(i64, month) - 3 else @as(i64, month) + 9;
    const doy = @divFloor(153 * mp + 2, 5) + @as(i64, day) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

const Civil = struct { year: i64, month: u8, day: u8 };

// Howard Hinnant's civil_from_days (inverse of daysFromCivil).
fn civilFromDays(days: i64) Civil {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const year = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day: u8 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1);
    const month: u8 = if (mp < 10) @intCast(mp + 3) else @intCast(mp - 9);
    return .{ .year = if (month <= 2) year + 1 else year, .month = month, .day = day };
}

test "iso8601 parser accepts valid timestamps" {
    const cases = [_]struct { text: []const u8, micros: i64 }{
        .{ .text = "1970-01-01T00:00:00Z", .micros = 0 },
        .{ .text = "1970-01-01T00:00:00", .micros = 0 },
        .{ .text = "2026-08-19T12:00:00Z", .micros = 1787140800000000 },
        .{ .text = "2026-08-19T12:00:00.5Z", .micros = 1787140800500000 },
        .{ .text = "2026-08-19T12:00:00.123456Z", .micros = 1787140800123456 },
        .{ .text = "2026-08-19T12:00:00.123456789Z", .micros = 1787140800123456 },
        .{ .text = "2026-08-19T14:00:00+02:00", .micros = 1787140800000000 },
        .{ .text = "2026-08-19T10:00:00-02:00", .micros = 1787140800000000 },
    };
    for (cases) |case| {
        const parsed = parseIso8601Micros(case.text) orelse {
            std.debug.panic("expected {s} to parse", .{case.text});
        };
        try std.testing.expectEqual(case.micros, parsed);
    }
}

test "iso8601 parser rejects malformed timestamps" {
    const bad = [_][]const u8{
        "",
        "2026-08-19",
        "2026-08-19 12:00:00",
        "2026-13-01T00:00:00Z",
        "2026-02-30T00:00:00Z",
        "2026-08-19T24:00:00Z",
        "2026-08-19T12:00:60Z",
        "2026-08-19T12:00:00x",
        "2026-08-19T12:00:00+25:00",
        "2026-08-19T12:00:00+02",
        "2026-08-19T12:00:00.1234567890Z",
        "not-a-time",
    };
    for (bad) |text| {
        try std.testing.expect(parseIso8601Micros(text) == null);
    }
}

test "iso micros round trip through format" {
    const formatted = try formatIsoMicros(std.testing.allocator, 1787140800123456);
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings("2026-08-19T12:00:00.123Z", formatted);
    try std.testing.expectEqual(@as(i64, 1787140800123000), parseIso8601Micros(formatted).?);
}

test "micros per 1m decimal parse and format round trip" {
    try std.testing.expectEqual(@as(u64, 3_000_000), parseMicrosPer1m("3.000000").?);
    try std.testing.expectEqual(@as(u64, 123_456), parseMicrosPer1m("0.123456").?);
    try std.testing.expectEqual(@as(u64, 0), parseMicrosPer1m("0").?);
    try std.testing.expectEqual(@as(u64, 0), parseMicrosPer1m("0.000000").?);
    try std.testing.expectEqual(@as(u64, 1), parseMicrosPer1m("0.000001").?);
    try std.testing.expectEqual(@as(u64, 999_999_999_999), parseMicrosPer1m("999999.999999").?);
    try std.testing.expectEqual(@as(u64, 1_000_000), parseMicrosPer1m("1").?);
    try std.testing.expectEqual(@as(u64, 3_000_500), parseMicrosPer1m("3.0005").?);

    // Formats with exactly six fraction digits.
    const formatted = try formatMicrosPer1m(std.testing.allocator, 3_000_000);
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings("3.000000", formatted);
    const small = try formatMicrosPer1m(std.testing.allocator, 123_456);
    defer std.testing.allocator.free(small);
    try std.testing.expectEqualStrings("0.123456", small);

    // Rejected shapes.
    try std.testing.expect(parseMicrosPer1m("") == null);
    try std.testing.expect(parseMicrosPer1m("-1.0") == null);
    try std.testing.expect(parseMicrosPer1m("1000000") == null);
    try std.testing.expect(parseMicrosPer1m("3.1234567") == null);
    try std.testing.expect(parseMicrosPer1m("abc") == null);
    try std.testing.expect(parseMicrosPer1m("3..0") == null);
    try std.testing.expect(parseMicrosPer1m(".5") == null);
}

test "micros to usd conversion is exact for the wire contract" {
    try std.testing.expectEqual(@as(f64, 3.0), microsToUsd(3_000_000));
    try std.testing.expectEqual(@as(f64, 0.123456), microsToUsd(123_456));
    try std.testing.expectEqual(@as(f64, 0.0), microsToUsd(0));
    try std.testing.expectEqual(@as(f64, 999999.999999), microsToUsd(999_999_999_999));
}
