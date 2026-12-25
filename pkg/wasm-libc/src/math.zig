const std = @import("std");
const math = std.math;

comptime {
    const symbols = @import("libc.zig").symbols;
    symbols(Of(f64), &.{ "pow", "atan2", "ldexp", "scalbn", "sinh", "asinh", "acosh", "atanh", "expm1", "tgamma", "lgamma", "nextafter" });
    for (.{ "pow", "atan2", "ldexp", "scalbn", "sinh", "asinh", "acosh", "atanh", "expm1", "tgamma", "lgamma", "nextafter" }) |name|
        @export(&@field(Of(f32), name), .{ .name = name ++ "f", .linkage = .weak, .visibility = .hidden });
}

fn Of(comptime T: type) type {
    return struct {
        pub fn pow(x: T, y: T) callconv(.c) T {
            return math.pow(T, x, y);
        }
        pub fn atan2(y: T, x: T) callconv(.c) T {
            return math.atan2(y, x);
        }
        pub fn ldexp(x: T, n: c_int) callconv(.c) T {
            return math.ldexp(x, n);
        }
        pub const scalbn = ldexp;
        pub fn sinh(x: T) callconv(.c) T {
            return math.sinh(x);
        }
        pub fn asinh(x: T) callconv(.c) T {
            return math.asinh(x);
        }
        pub fn acosh(x: T) callconv(.c) T {
            return math.acosh(x);
        }
        pub fn atanh(x: T) callconv(.c) T {
            return math.atanh(x);
        }
        pub fn expm1(x: T) callconv(.c) T {
            return math.expm1(x);
        }
        pub fn tgamma(x: T) callconv(.c) T {
            return math.gamma(T, x);
        }
        pub fn lgamma(x: T) callconv(.c) T {
            return math.lgamma(T, x);
        }
        pub fn nextafter(x: T, y: T) callconv(.c) T {
            return math.nextAfter(T, x, y);
        }
    };
}
