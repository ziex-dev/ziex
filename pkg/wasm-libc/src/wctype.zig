//! Zig's libc has some of these, but only from 0.18. ASCII is exact; beyond it, letters are
//! assumed (identifiers), without a case, and the Unicode space separators are spaces.
const std = @import("std");

comptime {
    @import("libc.zig").symbols(@This(), &.{ "iswalpha", "iswalnum", "iswdigit", "iswspace", "iswupper", "iswlower", "towupper", "towlower" });
}

pub fn iswalpha(c: u32) callconv(.c) c_int {
    return @intFromBool(if (c < 0x80) std.ascii.isAlphabetic(@intCast(c)) else !isUnicodeSpace(c));
}

pub fn iswalnum(c: u32) callconv(.c) c_int {
    return @intFromBool(iswdigit(c) != 0 or iswalpha(c) != 0);
}

pub fn iswdigit(c: u32) callconv(.c) c_int {
    return @intFromBool(c >= '0' and c <= '9');
}

pub fn iswspace(c: u32) callconv(.c) c_int {
    return @intFromBool(if (c < 0x80) std.ascii.isWhitespace(@intCast(c)) else isUnicodeSpace(c));
}

pub fn iswupper(c: u32) callconv(.c) c_int {
    return @intFromBool(towlower(c) != c);
}

pub fn iswlower(c: u32) callconv(.c) c_int {
    return @intFromBool(towupper(c) != c);
}

pub fn towupper(c: u32) callconv(.c) u32 {
    return if (c < 0x80) std.ascii.toUpper(@intCast(c)) else c;
}

pub fn towlower(c: u32) callconv(.c) u32 {
    return if (c < 0x80) std.ascii.toLower(@intCast(c)) else c;
}

fn isUnicodeSpace(c: u32) bool {
    return switch (c) {
        0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}
