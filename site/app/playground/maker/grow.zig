// Makes a wasm program grow its memory in big steps: `grow <in.wasm> <out.wasm>`.
// Zig's allocator asks for a page or so at a time, and Safari may copy the whole memory each time.
const std = @import("std");
const Allocator = std.mem.Allocator;

// 64 MiB.
const step_pages = 1024;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cwd = std.Io.Dir.cwd();
    const in = try cwd.readFileAlloc(init.io, args[1], arena, .unlimited);
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = try rewrite(arena, in) });
}

const Code = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn byte(self: *Code) !u8 {
        if (self.pos >= self.bytes.len) return error.InvalidWasm;
        defer self.pos += 1;
        return self.bytes[self.pos];
    }

    fn take(self: *Code, n: usize) ![]const u8 {
        if (n > self.bytes.len - self.pos) return error.InvalidWasm;
        defer self.pos += n;
        return self.bytes[self.pos..][0..n];
    }

    fn int(self: *Code) !u32 {
        var out: u64 = 0;
        for (0..5) |i| {
            const b = try self.byte();
            out |= @as(u64, b & 0x7f) << @intCast(7 * i);
            if (b & 0x80 == 0) return std.math.cast(u32, out) orelse error.InvalidWasm;
        }
        return error.InvalidWasm;
    }

    // Numbers whose value doesn't matter, signed ones too.
    fn skip(self: *Code, n: usize) !void {
        for (0..n) |_| while (try self.byte() & 0x80 != 0) {};
    }

    fn done(self: *const Code) bool {
        return self.pos == self.bytes.len;
    }
};

fn putInt(out: *std.ArrayList(u8), a: Allocator, value: usize) !void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) try out.append(a, @intCast((v & 0x7f) | 0x80));
    try out.append(a, @intCast(v));
}

fn putSized(out: *std.ArrayList(u8), a: Allocator, bytes: []const u8) !void {
    try putInt(out, a, bytes.len);
    try out.appendSlice(a, bytes);
}

fn rewrite(a: Allocator, in: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, in, "\x00asm\x01\x00\x00\x00")) return error.InvalidWasm;
    var functions: u32 = 0;
    var globals: u32 = 0;
    var type_index: u32 = 0;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, in[0..8]);
    var file: Code = .{ .bytes = in, .pos = 8 };
    var added: usize = 0;
    while (!file.done()) {
        const id = try file.byte();
        const body = try file.take(try file.int());
        var s: Code = .{ .bytes = body };
        var new: std.ArrayList(u8) = .empty;
        switch (id) {
            1 => {
                type_index = try s.int();
                try appended(&new, a, &s, type_index, &.{ 0x60, 1, 0x7f, 1, 0x7f });
                added += 1;
            },
            2 => {
                for (0..try s.int()) |_| {
                    for (0..2) |_| _ = try s.take(try s.int());
                    switch (try s.byte()) {
                        0 => {
                            _ = try s.int();
                            functions += 1;
                        },
                        3 => {
                            _ = try s.take(2);
                            globals += 1;
                        },
                        else => return error.UnsupportedImport,
                    }
                }
                try new.appendSlice(a, body);
            },
            3 => {
                const n = try s.int();
                functions += n;
                var index: std.ArrayList(u8) = .empty;
                try putInt(&index, a, type_index);
                try appended(&new, a, &s, n, index.items);
                added += 1;
            },
            6 => {
                const n = try s.int();
                globals += n;
                try appended(&new, a, &s, n, &.{ 0x7f, 1, 0x41, 0, 0x0b });
                added += 1;
            },
            10 => {
                if (added != 3) return error.MissingSection;
                const n = try s.int();
                try putInt(&new, a, n + 1);
                var found: usize = 0;
                for (0..n) |_| {
                    const code = try s.take(try s.int());
                    try putSized(&new, a, try replaced(a, code, functions, &found));
                }
                if (found == 0) return error.NeverGrows;
                try putSized(&new, a, try helper(a, globals));
                added += 1;
            },
            else => try new.appendSlice(a, body),
        }
        try out.append(a, id);
        try putSized(&out, a, new.items);
    }
    if (added != 4) return error.MissingSection;
    return out.items;
}

fn appended(out: *std.ArrayList(u8), a: Allocator, s: *Code, n: u32, item: []const u8) !void {
    try putInt(out, a, n + 1);
    try out.appendSlice(a, s.bytes[s.pos..]);
    try out.appendSlice(a, item);
}

// A function's code with calls to `helper` in place of `memory.grow`.
fn replaced(a: Allocator, code: []const u8, helper_index: u32, found: *usize) ![]const u8 {
    var c: Code = .{ .bytes = code };
    for (0..try c.int()) |_| {
        _ = try c.int();
        _ = try c.byte();
    }
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    while (!c.done()) {
        const start = c.pos;
        switch (try c.byte()) {
            0x02...0x04, 0x0c, 0x0d, 0x10, 0x12, 0x20...0x26, 0x41, 0x42, 0xd0, 0xd2 => try c.skip(1),
            0x0e => try c.skip(@as(usize, try c.int()) + 1),
            0x11, 0x13, 0x28...0x3e => try c.skip(2),
            0x1c => _ = try c.take(try c.int()),
            // It would tell of pages nobody was given yet.
            0x3f => return error.ReadsMemorySize,
            0x40 => {
                _ = try c.byte();
                try out.appendSlice(a, code[copied..start]);
                try out.append(a, 0x10);
                try putInt(&out, a, helper_index);
                copied = c.pos;
                found.* += 1;
            },
            0x43 => _ = try c.take(4),
            0x44 => _ = try c.take(8),
            0xfc => switch (try c.int()) {
                0...7 => {},
                8, 10, 12, 14 => try c.skip(2),
                9, 11, 13, 15, 16, 17 => try c.skip(1),
                else => return error.UnknownInstruction,
            },
            0xfd => switch (try c.int()) {
                0...11, 92, 93 => try c.skip(2),
                12, 13 => _ = try c.take(16),
                21...34 => _ = try c.byte(),
                84...91 => {
                    try c.skip(2);
                    _ = try c.byte();
                },
                else => {},
            },
            0x00, 0x01, 0x05, 0x0b, 0x0f, 0x1a, 0x1b, 0x45...0xc4, 0xd1 => {},
            else => return error.UnknownInstruction,
        }
    }
    if (copied == 0) return code;
    try out.appendSlice(a, code[copied..]);
    return out.items;
}

// fn (pages) end of what was given so far, or -1. The global is that end, 0 before the first call.
fn helper(a: Allocator, global: u32) ![]const u8 {
    var g: std.ArrayList(u8) = .empty;
    try putInt(&g, a, global);
    var step: std.ArrayList(u8) = .empty;
    try step.appendSlice(a, &.{ 0x41, (step_pages & 0x7f) | 0x80, step_pages >> 7 });
    comptime std.debug.assert(step_pages >> 7 < 0x40);
    return std.mem.concat(a, u8, &.{
        // Two locals: the memory's size, and the new end.
        &.{ 1, 2, 0x7f },
        &.{0x23},
        g.items,
        &.{ 0x45, 0x04, 0x40, 0x3f, 0, 0x24 },
        g.items,
        &.{0x0b},
        &.{ 0x3f, 0, 0x21, 1 },
        // if (end + pages > size)
        &.{0x23},
        g.items,
        &.{ 0x20, 0, 0x6a, 0x22, 2, 0x20, 1, 0x4b, 0x04, 0x40 },
        // if (grow(end + pages - size + step) == -1)
        &.{ 0x20, 2, 0x20, 1, 0x6b },
        step.items,
        &.{ 0x6a, 0x40, 0, 0x41, 0x7f, 0x46, 0x04, 0x40 },
        // if (grow(end + pages - size) == -1) return -1
        &.{ 0x20, 2, 0x20, 1, 0x6b, 0x40, 0, 0x41, 0x7f, 0x46, 0x04, 0x40, 0x41, 0x7f, 0x0f, 0x0b },
        &.{ 0x0b, 0x0b },
        &.{0x23},
        g.items,
        &.{ 0x20, 2, 0x24 },
        g.items,
        &.{0x0b},
    });
}
