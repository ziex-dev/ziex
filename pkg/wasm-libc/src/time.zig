//! The host's clock. There is no time zone, so local time is UTC.
const std = @import("std");
const epoch = std.time.epoch;
const libc = @import("libc.zig");

comptime {
    libc.symbols(@This(), &.{ "time", "clock", "clock_gettime", "gettimeofday", "difftime", "gmtime", "gmtime_r", "localtime", "localtime_r", "mktime", "timegm" });
}

const time_t = i64;
const Timespec = extern struct { sec: time_t, nsec: c_long, _: c_long = 0 };
const Timeval = extern struct { sec: time_t, usec: i64 };
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int = 0,
    gmtoff: c_long = 0,
    zone: [*:0]const u8 = "UTC",
};

// `io_now` in src/runtime/wasm/imports.zig.
extern "__zx" fn call(op: u32, source: u32, out: u32, c: u32, d: u32, e: u32, f: u32, g: u32) i32;

const Clock = enum(u32) { real, monotonic };

fn now(source: Clock) i64 {
    var ns: i64 = 0;
    _ = call(0, @backingInt(source), @intCast(@intFromPtr(&ns)), 0, 0, 0, 0, 0);
    return ns;
}

pub fn time(out: ?*time_t) callconv(.c) time_t {
    const t = @divFloor(now(.real), std.time.ns_per_s);
    if (out) |p| p.* = t;
    return t;
}

pub fn clock() callconv(.c) c_long {
    return @truncate(@divFloor(now(.monotonic), std.time.ns_per_us));
}

pub fn clock_gettime(id: c_int, out: *Timespec) callconv(.c) c_int {
    const ns = now(if (id == 0) .real else .monotonic);
    out.* = .{ .sec = @divFloor(ns, std.time.ns_per_s), .nsec = @intCast(@mod(ns, std.time.ns_per_s)) };
    return 0;
}

pub fn gettimeofday(out: ?*Timeval, _: ?*anyopaque) callconv(.c) c_int {
    const us = @divFloor(now(.real), std.time.ns_per_us);
    if (out) |p| p.* = .{ .sec = @divFloor(us, std.time.us_per_s), .usec = @mod(us, std.time.us_per_s) };
    return 0;
}

pub fn difftime(a: time_t, b: time_t) callconv(.c) f64 {
    return @floatFromInt(a - b);
}

// Days since 1970-01-01 to and from a date, by Howard Hinnant's civil calendar algorithms.
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * @mod(month + 9, 12) + 2, 5) + day - 1;
    return era * 146097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719468;
}

pub fn gmtime_r(t: *const time_t, out: *Tm) callconv(.c) ?*Tm {
    const days = @divFloor(t.*, epoch.secs_per_day);
    const secs = @mod(t.*, epoch.secs_per_day);
    const z = @addWithOverflow(days, 719468);
    const era = @divFloor(z[0], 146097);
    const doe = z[0] - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const month = @mod(mp + 2, 12) + 1;
    const year = yoe + era * 400 + @intFromBool(month <= 2);
    out.* = .{
        .sec = @intCast(@mod(secs, 60)),
        .min = @intCast(@mod(@divFloor(secs, 60), 60)),
        .hour = @intCast(@divFloor(secs, 3600)),
        .mday = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1),
        .mon = @intCast(month - 1),
        .year = std.math.cast(c_int, year - 1900) orelse {
            libc.errno = 75; // EOVERFLOW
            return null;
        },
        .wday = @intCast(@mod(days + 4, 7)),
        .yday = @intCast(days - daysFromCivil(year, 1, 1)),
    };
    return out;
}

var tm_buf: Tm = undefined;

pub fn gmtime(t: *const time_t) callconv(.c) ?*Tm {
    return gmtime_r(t, &tm_buf);
}

pub const localtime = gmtime;
pub const localtime_r = gmtime_r;

// Fields may be out of range; they are normalized, as C requires.
pub fn timegm(tm: *Tm) callconv(.c) time_t {
    const year = @as(i64, tm.year) + 1900 + @divFloor(tm.mon, 12);
    const days = daysFromCivil(year, @mod(tm.mon, 12) + 1, 1) + tm.mday - 1;
    const t = days * epoch.secs_per_day + @as(i64, tm.hour) * 3600 + @as(i64, tm.min) * 60 + tm.sec;
    _ = gmtime_r(&t, tm);
    return t;
}

pub const mktime = timegm;
