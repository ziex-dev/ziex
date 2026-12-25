//! printf's format strings. Floats are exact: every digit of the binary value, rounded half
//! to even, as glibc and musl print them.
const std = @import("std");
const Sink = @import("stdio.zig").Sink;
const va = @import("va_list.zig");

const Spec = struct {
    left: bool = false,
    plus: bool = false,
    space: bool = false,
    alt: bool = false,
    zero: bool = false,
    width: usize = 0,
    precision: ?usize = null,

    fn sign(s: Spec, negative: bool) []const u8 {
        return if (negative) "-" else if (s.plus) "+" else if (s.space) " " else "";
    }

    // Everything before `len` bytes of body: spaces, the prefix, then zeros.
    fn begin(s: Spec, out: *Sink, prefix: []const u8, len: usize, zero: bool) void {
        const fill = s.width -| (prefix.len + len);
        if (!s.left and !zero) out.pad(' ', fill);
        out.write(prefix);
        if (!s.left and zero) out.pad('0', fill);
    }

    fn end(s: Spec, out: *Sink, len: usize) void {
        if (s.left) out.pad(' ', s.width -| len);
    }
};

pub const Length = enum {
    int,
    char,
    short,
    long,
    long_long,
    long_double,

    pub fn parse(p: *[*:0]const u8) Length {
        const c = p.*[0];
        const twice = c != 0 and p.*[1] == c;
        const length: Length = switch (c) {
            'h' => if (twice) .char else .short,
            'l' => if (twice) .long_long else .long,
            'q', 'j' => .long_long,
            'z', 't' => .long,
            'L' => .long_double,
            else => return .int,
        };
        p.* += if ((c == 'h' or c == 'l') and twice) 2 else 1;
        return length;
    }
};

pub fn print(out: *Sink, fmt: [*:0]const u8, list: va.VaList) void {
    var args: va.Reader = .init(list);
    var p = fmt;
    while (true) {
        const start = p;
        while (p[0] != 0 and p[0] != '%') p += 1;
        out.write(start[0 .. p - start]);
        if (p[0] == 0) return;
        const percent = p;
        p += 1;

        var spec: Spec = .{};
        while (true) : (p += 1) switch (p[0]) {
            '-' => spec.left = true,
            '+' => spec.plus = true,
            ' ' => spec.space = true,
            '#' => spec.alt = true,
            '0' => spec.zero = true,
            else => break,
        };
        if (p[0] == '*') {
            p += 1;
            const w = args.next(c_int);
            if (w < 0) spec.left = true;
            spec.width = @abs(w);
        } else spec.width = number(&p);
        if (p[0] == '.') {
            p += 1;
            if (p[0] == '*') {
                p += 1;
                const n = args.next(c_int);
                spec.precision = if (n < 0) null else @intCast(n);
            } else spec.precision = number(&p);
        }

        const length = Length.parse(&p);
        const conversion = p[0];
        if (conversion == 0) return out.write(percent[0 .. p - percent]);
        p += 1;
        switch (conversion) {
            'd', 'i' => {
                const v: i64 = switch (length) {
                    .char => @as(i8, @truncate(args.next(c_int))),
                    .short => @as(i16, @truncate(args.next(c_int))),
                    .long_long, .long_double => args.next(i64),
                    else => args.next(c_int),
                };
                integer(out, spec, spec.sign(v < 0), @abs(v), 10, false);
            },
            'u', 'o', 'x', 'X' => {
                const v: u64 = switch (length) {
                    .char => @as(u8, @truncate(args.next(c_uint))),
                    .short => @as(u16, @truncate(args.next(c_uint))),
                    .long_long, .long_double => args.next(u64),
                    else => args.next(c_uint),
                };
                switch (conversion) {
                    'u' => integer(out, spec, "", v, 10, false),
                    'o' => integer(out, spec, "", v, 8, false),
                    'x' => integer(out, spec, if (spec.alt and v != 0) "0x" else "", v, 16, false),
                    else => integer(out, spec, if (spec.alt and v != 0) "0X" else "", v, 16, true),
                }
            },
            'p' => integer(out, spec, "0x", args.next(usize), 16, false),
            'c' => {
                var buf: [4]u8 = undefined;
                const c = args.next(c_uint);
                const n = if (length == .long) utf8(@truncate(c), &buf) else blk: {
                    buf[0] = @truncate(c);
                    break :blk 1;
                };
                string(out, spec, buf[0..n]);
            },
            's' => if (length == .long)
                wideString(out, spec, args.next(?[*:0]const u32))
            else {
                const s = args.next(?[*:0]const u8) orelse "(null)";
                string(out, spec, if (spec.precision) |n| s[0 .. std.mem.findScalar(u8, s[0..n], 0) orelse n] else std.mem.span(s));
            },
            'f', 'F', 'e', 'E', 'g', 'G', 'a', 'A' => {
                const v: f64 = if (length == .long_double) @floatCast(args.next(f128)) else args.next(f64);
                float(out, spec, v, conversion);
            },
            'n' => switch (length) {
                .char => args.next(*i8).* = @truncate(@as(isize, @bitCast(out.len()))),
                .short => args.next(*i16).* = @truncate(@as(isize, @bitCast(out.len()))),
                .long_long, .long_double => args.next(*align(1) i64).* = @intCast(out.len()),
                else => args.next(*c_int).* = @intCast(out.len()),
            },
            '%' => out.write("%"),
            else => out.write(percent[0 .. p - percent]),
        }
    }
}

pub fn number(p: *[*:0]const u8) usize {
    var n: usize = 0;
    while (std.ascii.isDigit(p.*[0])) : (p.* += 1) n = n *| 10 +| (p.*[0] - '0');
    return n;
}

fn utf8(c: u32, buf: *[4]u8) usize {
    return std.unicode.utf8Encode(std.math.cast(u21, c) orelse 0xFFFD, buf) catch std.unicode.utf8Encode(0xFFFD, buf) catch unreachable;
}

fn string(out: *Sink, spec: Spec, s: []const u8) void {
    spec.begin(out, "", s.len, false);
    out.write(s);
    spec.end(out, s.len);
}

fn wideString(out: *Sink, spec: Spec, ptr: ?[*:0]const u32) void {
    const s = ptr orelse return string(out, spec, "(null)");
    var buf: [4]u8 = undefined;
    var len: usize = 0;
    var i: usize = 0;
    while (s[i] != 0) : (i += 1) {
        const n = utf8(s[i], &buf);
        if (spec.precision) |max| if (len + n > max) break;
        len += n;
    }
    spec.begin(out, "", len, false);
    for (s[0..i]) |c| out.write(buf[0..utf8(c, &buf)]);
    spec.end(out, len);
}

fn integer(out: *Sink, spec: Spec, prefix: []const u8, value: u64, base: u8, upper: bool) void {
    var buf: [22]u8 = undefined;
    var i = buf.len;
    var v = value;
    while (v != 0) : (v /= base) {
        i -= 1;
        buf[i] = std.fmt.digitToChar(@intCast(v % base), if (upper) .upper else .lower);
    }
    const digits = buf[i..];
    var zeros = (spec.precision orelse 1) -| digits.len;
    if (base == 8 and spec.alt and zeros == 0) zeros = 1;
    if (base == 8 and spec.alt and value == 0) zeros = @max(1, spec.precision orelse 1);
    spec.begin(out, prefix, zeros + digits.len, spec.zero and spec.precision == null);
    out.pad('0', zeros);
    out.write(digits);
    spec.end(out, prefix.len + zeros + digits.len);
}

/// The exact decimal digits of a finite float: 0.d₀d₁d₂… × 10^point.
const Decimal = struct {
    // The most digits a double has is 767, plus one for a carry and up to 8 from alignment.
    buf: [800]u8 = undefined,
    start: usize = 1,
    len: usize = 0,
    point: i32 = 0,

    const limb_base: u32 = 1_000_000_000;

    fn init(d: *Decimal, value: f64) void {
        d.* = .{};
        const bits: u64 = @bitCast(@abs(value));
        if (bits == 0) return;
        const biased: i32 = @intCast(bits >> 52);
        const fraction = bits & ((1 << 52) - 1);
        const m: u64 = if (biased == 0) fraction else fraction | (1 << 52);
        var e = @as(i32, @max(biased, 1)) - 1075;

        // Base 1e9, most significant first; the units limb is at `units`.
        const units = 36;
        var limbs: [units + 124]u32 = @splat(0);
        limbs[units] = @intCast(m % limb_base);
        limbs[units - 1] = @intCast(m / limb_base);
        var first: usize = units - 1;
        var last: usize = units;
        while (e > 0) {
            const shift: u5 = @intCast(@min(e, 29));
            var carry: u64 = 0;
            var i = last + 1;
            while (i > first) {
                i -= 1;
                const x = (@as(u64, limbs[i]) << shift) + carry;
                limbs[i] = @intCast(x % limb_base);
                carry = x / limb_base;
            }
            if (carry != 0) {
                first -= 1;
                limbs[first] = @intCast(carry);
            }
            e -= shift;
        }
        while (e < 0) {
            const shift: u5 = @intCast(@min(-e, 9));
            var carry: u32 = 0;
            for (limbs[first .. last + 1]) |*x| {
                const low = x.* & ((@as(u32, 1) << shift) - 1);
                x.* = (x.* >> shift) + carry;
                carry = (limb_base >> shift) * low;
            }
            if (carry != 0) {
                last += 1;
                limbs[last] = carry;
            }
            while (first < last and limbs[first] == 0) first += 1;
            e += shift;
        }
        while (limbs[first] == 0) first += 1;

        for (limbs[first .. last + 1]) |limb| {
            var x = limb;
            var i: usize = 9;
            while (i > 0) {
                i -= 1;
                d.buf[d.start + d.len + i] = @intCast('0' + x % 10);
                x /= 10;
            }
            d.len += 9;
        }
        d.point = (units + 1 - @as(i32, @intCast(first))) * 9;
        while (d.buf[d.start] == '0') {
            d.start += 1;
            d.len -= 1;
            d.point -= 1;
        }
        d.trim();
    }

    fn trim(d: *Decimal) void {
        while (d.len > 0 and d.buf[d.start + d.len - 1] == '0') d.len -= 1;
    }

    // Keeps the first `keep` digits.
    fn round(d: *Decimal, keep: i64) void {
        if (keep >= d.len) return;
        if (keep < 0) {
            d.len = 0;
            return;
        }
        const n: usize = @intCast(keep);
        const digits = d.buf[d.start..][0..d.len];
        const odd = n > 0 and (digits[n - 1] - '0') % 2 == 1;
        const up = digits[n] > '5' or (digits[n] == '5' and (d.len > n + 1 or odd));
        d.len = n;
        if (up) {
            while (d.len > 0 and digits[d.len - 1] == '9') d.len -= 1;
            if (d.len > 0) {
                digits[d.len - 1] += 1;
            } else {
                digits[0] = '1';
                d.len = 1;
                d.point += 1;
            }
        }
        d.trim();
    }

    // Digits `from` to `to`, with zeros on either side of the ones there are.
    fn write(d: *const Decimal, out: *Sink, from: i64, to: i64) void {
        const len: i64 = @intCast(d.len);
        const a = std.math.clamp(0, from, to);
        const b = std.math.clamp(len, a, to);
        out.pad('0', @intCast(a - from));
        const s: usize = @intCast(std.math.clamp(a, 0, len));
        out.write(d.buf[d.start + s ..][0..@intCast(b - @min(a, b))]);
        out.pad('0', @intCast(to - b));
    }

    fn exponent(d: *const Decimal) i32 {
        return if (d.len == 0) 0 else d.point - 1;
    }
};

fn float(out: *Sink, spec: Spec, value: f64, conversion: u8) void {
    const upper = std.ascii.isUpper(conversion);
    const sign = spec.sign(std.math.signbit(value));
    if (!std.math.isFinite(value)) {
        const name = if (std.math.isNan(value)) (if (upper) "NAN" else "nan") else if (upper) "INF" else "inf";
        spec.begin(out, sign, name.len, false);
        out.write(name);
        return spec.end(out, sign.len + name.len);
    }
    const kind = conversion | 0x20;
    if (kind == 'a') return hexFloat(out, spec, value, sign, upper);

    var d: Decimal = undefined;
    d.init(value);
    var precision: i64 = @intCast(@min(spec.precision orelse 6, std.math.maxInt(i32)));
    var scientific = kind == 'e';
    if (kind == 'g') {
        precision = @max(precision, 1);
        d.round(precision);
        const x = d.exponent();
        scientific = x < -4 or x >= precision;
        const all = if (scientific) precision - 1 else precision - 1 - x;
        // Without `#`, no trailing zeros.
        const used = @as(i64, @intCast(d.len)) - (if (scientific) 1 else d.point);
        precision = if (spec.alt) all else @min(all, @max(0, used));
    } else {
        d.round(if (scientific) precision + 1 else precision + d.point);
    }

    const point = precision > 0 or spec.alt;
    var exp_buf: [8]u8 = undefined;
    var exp: []const u8 = "";
    if (scientific) {
        const x = d.exponent();
        exp = std.fmt.bufPrint(&exp_buf, "{c}{c}{d:0>2}", .{ @as(u8, if (upper) 'E' else 'e'), @as(u8, if (x < 0) '-' else '+'), @abs(x) }) catch unreachable;
    }
    // Digits before the point.
    const whole: i64 = if (scientific) 1 else @max(d.point, if (d.len == 0) 1 else d.point);
    const shown = @max(whole, 1);
    const len: usize = @intCast(shown + @intFromBool(point) + precision + @as(i64, @intCast(exp.len)));
    spec.begin(out, sign, len, spec.zero);
    // An empty decimal is 0; its `point` means nothing.
    const units: i64 = if (scientific or d.len == 0) 1 else d.point;
    if (units <= 0) out.write("0") else d.write(out, 0, units);
    if (point) out.write(".");
    d.write(out, units, units + precision);
    out.write(exp);
    spec.end(out, sign.len + len);
}

fn hexFloat(out: *Sink, spec: Spec, value: f64, sign: []const u8, upper: bool) void {
    const bits: u64 = @bitCast(@abs(value));
    var m = bits & ((1 << 52) - 1);
    var e: i32 = @as(i32, @intCast(bits >> 52)) - 1023;
    if (bits == 0) {
        e = 0;
    } else if (e == -1023) {
        const shift: u6 = @intCast(@clz(m) - 11);
        m <<= shift;
        e = -1022 - @as(i32, shift);
    } else m |= 1 << 52;

    var digits: usize = 13;
    if (spec.precision) |n| {
        if (n < 13) {
            const drop: u6 = @intCast(4 * (13 - n));
            const half = @as(u64, 1) << (drop - 1);
            const rest = m & (half * 2 - 1);
            m >>= drop;
            if (rest > half or (rest == half and m & 1 == 1)) m += 1;
            m <<= drop;
        }
        digits = n;
    } else {
        while (digits > 0 and (m >> @intCast(4 * (13 - digits))) & 0xF == 0) digits -= 1;
    }

    var prefix_buf: [3]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "{s}{s}", .{ sign, if (upper) "0X" else "0x" }) catch unreachable;
    var exp_buf: [8]u8 = undefined;
    const exp = std.fmt.bufPrint(&exp_buf, "{c}{c}{d}", .{ @as(u8, if (upper) 'P' else 'p'), @as(u8, if (e < 0) '-' else '+'), @abs(e) }) catch unreachable;
    const point = digits > 0 or spec.alt;
    const len = 1 + @as(usize, @intFromBool(point)) + digits + exp.len;
    spec.begin(out, prefix, len, spec.zero);
    out.pad(@intCast('0' + (m >> 52)), 1);
    if (point) out.write(".");
    for (0..@min(digits, 13)) |i| {
        const x: u8 = @intCast((m >> @intCast(48 - 4 * i)) & 0xF);
        out.pad(std.fmt.digitToChar(x, if (upper) .upper else .lower), 1);
    }
    out.pad('0', digits -| 13);
    out.write(exp);
    spec.end(out, prefix.len + len);
}
