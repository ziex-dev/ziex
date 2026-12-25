//! Reading numbers and sscanf.
const std = @import("std");
const libc = @import("libc.zig");
const format = @import("format.zig");
const va = @import("va_list.zig");

comptime {
    libc.symbols(@This(), &.{ "strtod", "strtof", "strtold", "atof", "sscanf", "vsscanf" });
}

// How much of `s`, after any space, is a float as C reads one.
fn floatLen(s: []const u8) usize {
    var i: usize = 0;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
    for ([_][]const u8{ "infinity", "inf", "nan" }) |name| {
        if (std.ascii.startsWithIgnoreCase(s[i..], name)) return i + name.len;
    }
    const hex = s.len > i + 2 and s[i] == '0' and s[i + 1] | 0x20 == 'x' and
        (std.ascii.isHex(s[i + 2]) or (s[i + 2] == '.' and s.len > i + 3 and std.ascii.isHex(s[i + 3])));
    if (hex) i += 2;
    var digits: usize = 0;
    var point = false;
    while (i < s.len) : (i += 1) {
        if (if (hex) std.ascii.isHex(s[i]) else std.ascii.isDigit(s[i])) {
            digits += 1;
        } else if (s[i] == '.' and !point) {
            point = true;
        } else break;
    }
    if (digits == 0) return 0;
    if (i < s.len and s[i] | 0x20 == @as(u8, if (hex) 'p' else 'e')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '-' or s[j] == '+')) j += 1;
        const from = j;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        if (j > from) i = j;
    }
    return i;
}

fn parse(comptime T: type, s: []const u8) T {
    const v = std.fmt.parseFloat(T, s) catch return 0;
    const digit = std.mem.findAny(u8, s, "123456789");
    if ((std.math.isInf(v) and digit != null and std.mem.findAny(u8, s, "nN") == null) or (v == 0 and nonZero(s)))
        libc.errno = 34; // ERANGE
    return v;
}

// Whether the digits before the exponent aren't all 0.
fn nonZero(s: []const u8) bool {
    for (s, 0..) |c, i| switch (c) {
        '-', '+', '.', '0' => {},
        'x', 'X' => {},
        'e', 'E' => return i > 1 and s[1] | 0x20 == 'x',
        'p', 'P' => return false,
        else => return true,
    };
    return false;
}

fn read(comptime T: type, ptr: [*:0]const u8, end: ?*[*:0]const u8) T {
    var p = ptr;
    while (std.ascii.isWhitespace(p[0])) p += 1;
    const s = std.mem.span(p);
    const n = floatLen(s);
    if (end) |e| e.* = if (n == 0) ptr else p + n;
    return if (n == 0) 0 else parse(T, s[0..n]);
}

pub fn strtod(s: [*:0]const u8, end: ?*[*:0]const u8) callconv(.c) f64 {
    return read(f64, s, end);
}

pub fn strtof(s: [*:0]const u8, end: ?*[*:0]const u8) callconv(.c) f32 {
    return read(f32, s, end);
}

pub fn strtold(s: [*:0]const u8, end: ?*[*:0]const u8) callconv(.c) f128 {
    return read(f128, s, end);
}

pub fn atof(s: [*:0]const u8) callconv(.c) f64 {
    return read(f64, s, null);
}

pub fn vsscanf(input: [*:0]const u8, fmt: [*:0]const u8, list: va.VaList) callconv(.c) c_int {
    var args: va.Reader = .init(list);
    const in = std.mem.span(input);
    var i: usize = 0;
    var p = fmt;
    var count: c_int = 0;
    while (p[0] != 0) {
        if (std.ascii.isWhitespace(p[0])) {
            p += 1;
            skipSpace(in, &i);
            continue;
        }
        if (p[0] != '%') {
            if (i == in.len) return if (count == 0) -1 else count;
            if (in[i] != p[0]) return count;
            i += 1;
            p += 1;
            continue;
        }
        p += 1;
        const store = p[0] != '*';
        if (!store) p += 1;
        const given = format.number(&p);
        const length = format.Length.parse(&p);
        const conversion = p[0];
        if (conversion == 0) return count;
        p += 1;

        if (conversion == 'n') {
            if (store) storeInt(&args, length, @intCast(i));
            continue;
        }
        if (conversion != 'c' and conversion != '[') skipSpace(in, &i);
        if (conversion == '%') {
            if (i == in.len) return if (count == 0) -1 else count;
            if (in[i] != '%') return count;
            i += 1;
            continue;
        }
        if (i == in.len) return if (count == 0) -1 else count;
        const rest = in[i..][0..@min(if (given == 0) in.len else given, in.len - i)];
        switch (conversion) {
            'd', 'i', 'u', 'o', 'x', 'X', 'p' => {
                const int = scanInt(rest, switch (conversion) {
                    'i' => 0,
                    'o' => 8,
                    'x', 'X', 'p' => 16,
                    else => 10,
                }) orelse return count;
                i += int.len;
                if (store) storeInt(&args, if (conversion == 'p') .long else length, int.value);
            },
            'f', 'F', 'e', 'E', 'g', 'G', 'a', 'A' => {
                const n = floatLen(rest);
                if (n == 0) return count;
                i += n;
                if (store) switch (length) {
                    .long => args.next(*f64).* = parse(f64, rest[0..n]),
                    .long_double => args.next(*f128).* = parse(f128, rest[0..n]),
                    else => args.next(*f32).* = parse(f32, rest[0..n]),
                };
            },
            'c' => {
                const n = @max(given, 1);
                if (rest.len < n and given > 0) return if (count == 0) -1 else count;
                if (store) @memcpy(args.next([*]u8)[0..n], in[i..][0..n]);
                i += n;
            },
            's', '[' => {
                var set: std.bit_set.Static(256) = .empty;
                if (conversion == 's') {
                    for (0..256) |c| set.setValue(c, !std.ascii.isWhitespace(@intCast(c)));
                } else p = scanSet(p, &set) orelse return count;
                var n: usize = 0;
                while (n < rest.len and set.isSet(rest[n])) n += 1;
                if (n == 0) return count;
                if (store) {
                    const out = args.next([*]u8);
                    @memcpy(out[0..n], rest[0..n]);
                    out[n] = 0;
                }
                i += n;
            },
            else => return count,
        }
        if (store) count += 1;
    }
    return count;
}

pub const sscanf = vsscanf;

fn skipSpace(in: []const u8, i: *usize) void {
    while (i.* < in.len and std.ascii.isWhitespace(in[i.*])) i.* += 1;
}

fn storeInt(args: *va.Reader, length: format.Length, value: u64) void {
    switch (length) {
        .char => args.next(*u8).* = @truncate(value),
        .short => args.next(*u16).* = @truncate(value),
        .long_long, .long_double => args.next(*u64).* = value,
        else => args.next(*u32).* = @truncate(value),
    }
}

fn scanInt(s: []const u8, base_hint: u8) ?struct { value: u64, len: usize } {
    var i: usize = 0;
    const negative = s[0] == '-';
    if (negative or s[0] == '+') i += 1;
    var base = base_hint;
    if ((base == 0 or base == 16) and s.len > i + 2 and s[i] == '0' and s[i + 1] | 0x20 == 'x' and std.ascii.isHex(s[i + 2])) {
        i += 2;
        base = 16;
    } else if (base == 0) base = if (i < s.len and s[i] == '0') 8 else 10;
    const from = i;
    var v: u64 = 0;
    while (i < s.len) : (i += 1) v = v *% base +% (std.fmt.charToDigit(s[i], base) catch break);
    if (i == from) return null;
    return .{ .value = if (negative) 0 -% v else v, .len = i };
}

// `[a-z]` from just after the bracket. Returns what follows it.
fn scanSet(ptr: [*:0]const u8, set: *std.bit_set.Static(256)) ?[*:0]const u8 {
    var p = ptr;
    const invert = p[0] == '^';
    if (invert) p += 1;
    const first = p;
    while (p[0] != ']' or p == first) {
        if (p[0] == 0) return null;
        if (p[1] == '-' and p[2] != ']' and p[2] != 0) {
            var c: usize = p[0];
            while (c <= p[2]) : (c += 1) set.set(c);
            p += 3;
        } else {
            set.set(p[0]);
            p += 1;
        }
    }
    if (invert) set.toggleAll();
    return p + 1;
}
