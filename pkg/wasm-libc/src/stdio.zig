//! printf and the standard streams. stdout and stderr go to the host's log, a line at a time.
//! There are no files.
const std = @import("std");
const libc = @import("libc.zig");
const format = @import("format.zig");
const VaList = @import("va_list.zig").VaList;

comptime {
    libc.symbols(@This(), &.{
        "snprintf", "vsnprintf", "sprintf", "vsprintf", "asprintf", "vasprintf",
        "printf",   "vprintf",   "fprintf", "vfprintf", "puts",     "putchar",
        "fputs",    "fputc",     "putc",    "fwrite",   "fflush",   "stdin",
        "stdout",   "stderr",    "fopen",   "fdopen",   "freopen",  "fclose",
        "fread",    "fgets",     "fgetc",   "getc",     "fseek",    "ftell",
        "rewind",   "feof",      "ferror",  "clearerr",
    });
}

const File = struct {
    level: u32,
    len: usize = 0,
    line: [1024]u8 = undefined,

    fn write(f: *File, bytes: []const u8) void {
        for (bytes) |b| {
            if (b == '\n') {
                f.flush(true);
                continue;
            }
            if (f.len == f.line.len) f.flush(true);
            f.line[f.len] = b;
            f.len += 1;
        }
    }

    fn flush(f: *File, empty: bool) void {
        if (f.len == 0 and !empty) return;
        log(f.level, @intFromPtr(&f.line), f.len);
        f.len = 0;
    }
};

// Levels are `std.log.Level`'s.
extern "__zx" fn log(level: u32, ptr: usize, len: usize) void;

var in: File = .{ .level = 2 };
var out: File = .{ .level = 2 };
var err: File = .{ .level = 0 };

pub var stdin: *File = &in;
pub var stdout: *File = &out;
pub var stderr: *File = &err;

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    err.write(std.fmt.bufPrint(&buf, fmt, args) catch &buf);
}

/// Where formatted text goes. Counts what doesn't fit, as `snprintf` returns.
pub const Sink = union(enum) {
    buffer: struct { ptr: ?[*]u8, cap: usize, len: usize = 0 },
    file: struct { file: *File, len: usize = 0 },

    pub fn write(s: *Sink, bytes: []const u8) void {
        switch (s.*) {
            .buffer => |*b| {
                if (b.len < b.cap) {
                    const n = @min(bytes.len, b.cap - b.len);
                    @memcpy(b.ptr.?[b.len..][0..n], bytes[0..n]);
                }
                b.len += bytes.len;
            },
            .file => |*f| {
                f.file.write(bytes);
                f.len += bytes.len;
            },
        }
    }

    pub fn pad(s: *Sink, byte: u8, count: usize) void {
        const chunk: [32]u8 = @splat(byte);
        var left = count;
        while (left > 0) {
            const n = @min(left, chunk.len);
            s.write(chunk[0..n]);
            left -= n;
        }
    }

    pub fn len(s: *const Sink) usize {
        return switch (s.*) {
            inline else => |x| x.len,
        };
    }
};

fn result(n: usize) c_int {
    return std.math.cast(c_int, n) orelse {
        libc.errno = 75; // EOVERFLOW
        return -1;
    };
}

// In the wasm C ABI `...` arrives as one pointer to the arguments, just as a `va_list` does.
pub fn vsnprintf(buf: ?[*]u8, size: usize, fmt: [*:0]const u8, args: VaList) callconv(.c) c_int {
    var sink: Sink = .{ .buffer = .{ .ptr = buf, .cap = size -| 1 } };
    format.print(&sink, fmt, args);
    if (size > 0) buf.?[@min(sink.len(), size - 1)] = 0;
    return result(sink.len());
}

pub const snprintf = vsnprintf;

pub fn vsprintf(buf: [*]u8, fmt: [*:0]const u8, args: VaList) callconv(.c) c_int {
    return vsnprintf(buf, std.math.maxInt(c_int), fmt, args);
}

pub const sprintf = vsprintf;

extern fn malloc(usize) ?[*]u8;

pub fn vasprintf(ptr: *?[*]u8, fmt: [*:0]const u8, args: VaList) callconv(.c) c_int {
    ptr.* = null;
    const n = vsnprintf(null, 0, fmt, args);
    if (n < 0) return n;
    const size = @as(usize, @intCast(n)) + 1;
    ptr.* = malloc(size) orelse return -1;
    return vsnprintf(ptr.*, size, fmt, args);
}

pub const asprintf = vasprintf;

pub fn vfprintf(file: *File, fmt: [*:0]const u8, args: VaList) callconv(.c) c_int {
    var sink: Sink = .{ .file = .{ .file = file } };
    format.print(&sink, fmt, args);
    return result(sink.len());
}

pub const fprintf = vfprintf;

pub fn vprintf(fmt: [*:0]const u8, args: VaList) callconv(.c) c_int {
    return vfprintf(stdout, fmt, args);
}

pub const printf = vprintf;

pub fn puts(s: [*:0]const u8) callconv(.c) c_int {
    stdout.write(std.mem.span(s));
    stdout.write("\n");
    return 0;
}

pub fn fputs(s: [*:0]const u8, file: *File) callconv(.c) c_int {
    file.write(std.mem.span(s));
    return 0;
}

pub fn fputc(c: c_int, file: *File) callconv(.c) c_int {
    const byte: u8 = @truncate(@as(c_uint, @bitCast(c)));
    file.write(&.{byte});
    return byte;
}

pub const putc = fputc;

pub fn putchar(c: c_int) callconv(.c) c_int {
    return fputc(c, stdout);
}

pub fn fwrite(ptr: [*]const u8, size: usize, count: usize, file: *File) callconv(.c) usize {
    file.write(ptr[0 .. size * count]);
    return if (size == 0) 0 else count;
}

pub fn fflush(file: ?*File) callconv(.c) c_int {
    if (file) |f| f.flush(false) else {
        out.flush(false);
        err.flush(false);
    }
    return 0;
}

pub fn fopen(_: [*:0]const u8, _: [*:0]const u8) callconv(.c) ?*File {
    libc.errno = 2; // ENOENT
    return null;
}

pub fn fdopen(_: c_int, _: [*:0]const u8) callconv(.c) ?*File {
    libc.errno = 9; // EBADF
    return null;
}

pub fn freopen(path: ?[*:0]const u8, mode: [*:0]const u8, _: *File) callconv(.c) ?*File {
    return fopen(path orelse "", mode);
}

pub fn fclose(file: *File) callconv(.c) c_int {
    return fflush(file);
}

// Only the standard streams get this far: reading them is at the end, seeking fails.
pub fn fread(_: ?*anyopaque, _: usize, _: usize, _: *File) callconv(.c) usize {
    return 0;
}

pub fn fgets(_: [*]u8, _: c_int, _: *File) callconv(.c) ?[*]u8 {
    return null;
}

pub fn fgetc(_: *File) callconv(.c) c_int {
    return -1;
}

pub const getc = fgetc;

pub fn fseek(_: *File, _: c_long, _: c_int) callconv(.c) c_int {
    libc.errno = 29; // ESPIPE
    return -1;
}

pub fn ftell(_: *File) callconv(.c) c_long {
    libc.errno = 29; // ESPIPE
    return -1;
}

pub fn rewind(_: *File) callconv(.c) void {}

pub fn feof(_: *File) callconv(.c) c_int {
    return 1;
}

pub fn ferror(_: *File) callconv(.c) c_int {
    return 0;
}

pub fn clearerr(_: *File) callconv(.c) void {}
