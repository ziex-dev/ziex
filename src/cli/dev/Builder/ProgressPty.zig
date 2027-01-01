/// Reads the build runner's `std.Progress` tree through a pty on its stderr.
///
/// BSP only reports step boundaries, and `zig build` does not forward
/// `ZIG_PROGRESS` to the runner, so the terminal drawing is the only place
/// that shows what a step is doing (`Semantic Analysis`, `Linking [n/m]`, ...).
const ProgressPty = @This();

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

master: Io.File,
/// Handed to the child as stderr; closed once it has been spawned.
replica: ?Io.File,
/// The newest complete frame as plain text, indented 3 columns per level.
frame: std.ArrayList(u8) = .empty,

pub const supported = switch (builtin.os.tag) {
    .linux, .macos => true,
    else => false,
};

/// What a step is doing, e.g. `Linking 5530/5535`. Points into the latched
/// frame, so it is valid until the next `feed` or `reset`.
pub const Phase = struct {
    name: []const u8,
    completed: u32,
    /// 0 when unknown.
    total: u32,

    pub fn hash(p: Phase) u64 {
        var h: std.hash.Wyhash = .init(0);
        h.update(p.name);
        h.update(std.mem.asBytes(&p.completed));
        h.update(std.mem.asBytes(&p.total));
        return h.final();
    }
};

const begin_sync = "\x1b[?2026h";
const end_sync = "\x1b[?2026l";
const indent = 3;

// Large enough that the runner never truncates a name or drops a row.
const window: std.posix.winsize = .{ .row = 512, .col = 512, .xpixel = 0, .ypixel = 0 };

pub fn open(io: Io) !ProgressPty {
    if (!supported) return error.Unsupported;

    const master = try Io.Dir.openFileAbsolute(io, "/dev/ptmx", .{ .mode = .read_write });
    errdefer master.close(io);

    var name_buf: [128]u8 = undefined;
    const replica_path = switch (builtin.os.tag) {
        .macos => path: {
            try ioctl(io, master, darwin.TIOCPTYGRANT, null);
            try ioctl(io, master, darwin.TIOCPTYUNLK, null);
            try ioctl(io, master, darwin.TIOCPTYGNAME, &name_buf);
            break :path std.mem.sliceTo(&name_buf, 0);
        },
        .linux => path: {
            var unlock: c_int = 0;
            try ioctl(io, master, std.os.linux.T.IOCSPTLCK, &unlock);
            var index: c_uint = undefined;
            try ioctl(io, master, std.os.linux.T.IOCGPTN, &index);
            break :path try std.mem.print(&name_buf, "/dev/pts/{d}", .{index});
        },
        else => comptime unreachable,
    };

    const replica = try Io.Dir.openFileAbsolute(io, replica_path, .{ .mode = .read_write });
    errdefer replica.close(io);

    var size = window;
    try ioctl(io, replica, switch (builtin.os.tag) {
        .macos => darwin.TIOCSWINSZ,
        .linux => std.os.linux.T.IOCSWINSZ,
        else => comptime unreachable,
    }, &size);

    return .{ .master = master, .replica = replica };
}

pub fn deinit(pty: *ProgressPty, io: Io, gpa: Allocator) void {
    pty.closeReplica(io);
    pty.master.close(io);
    pty.frame.deinit(gpa);
}

/// Call after spawning so the master sees the end once the child exits.
pub fn closeReplica(pty: *ProgressPty, io: Io) void {
    if (pty.replica) |replica| replica.close(io);
    pty.replica = null;
}

/// Forgets the latched frame, e.g. when a new build starts.
pub fn reset(pty: *ProgressPty) void {
    pty.frame.clearRetainingCapacity();
}

/// Latches the newest complete frame buffered in `r`, consuming everything
/// before it. Returns whether a new frame was latched.
pub fn feed(pty: *ProgressPty, gpa: Allocator, r: *Io.Reader) Allocator.Error!bool {
    const buffered = r.buffered();
    const end = std.mem.findLast(u8, buffered, end_sync) orelse {
        // Keep an unfinished frame, or a tail that may begin one; drop the rest.
        const keep_from = std.mem.findLast(u8, buffered, begin_sync) orelse (buffered.len -| (begin_sync.len - 1));
        r.toss(keep_from);
        return false;
    };
    defer r.toss(end + end_sync.len);
    const begin = std.mem.findLast(u8, buffered[0..end], begin_sync) orelse return false;
    try pty.latch(gpa, buffered[begin + begin_sync.len .. end]);
    return true;
}

/// The last child of `step` in the latched frame: the phase it most recently started.
pub fn phase(pty: *const ProgressPty, step: []const u8) ?Phase {
    // The runner caps node names, so a long step name only matches its prefix.
    const step_name = step[0..@min(step.len, std.Progress.Node.max_name_len)];
    var step_depth: ?usize = null;
    var found: ?Phase = null;
    var lines = std.mem.splitScalar(u8, pty.frame.items, '\n');
    while (lines.next()) |line| {
        const node = Node.parse(line) orelse continue;
        if (step_depth) |depth| {
            if (node.depth <= depth) break;
            if (node.depth == depth + 1) found = node.phase;
        } else if (std.mem.eql(u8, node.phase.name, step_name)) {
            step_depth = node.depth;
        }
    }
    return found;
}

/// Strips the frame's escape sequences; tree glyphs become spaces so each
/// line's indentation gives its depth.
fn latch(pty: *ProgressPty, gpa: Allocator, frame: []const u8) Allocator.Error!void {
    pty.frame.clearRetainingCapacity();
    try pty.frame.ensureTotalCapacity(gpa, frame.len);
    var line_drawing = false;
    var i: usize = 0;
    while (i < frame.len) {
        const byte = frame[i];
        if (byte != 0x1b) {
            i += 1;
            if (byte == '\r') continue;
            pty.frame.appendAssumeCapacity(if (line_drawing and byte != '\n') ' ' else byte);
            continue;
        }
        if (i + 1 >= frame.len) break;
        switch (frame[i + 1]) {
            // CSI: parameters until a final byte in 0x40...0x7e.
            '[' => {
                i += 2;
                while (i < frame.len and (frame[i] < 0x40 or frame[i] > 0x7e)) i += 1;
                i += 1;
            },
            // OSC: until BEL or ST.
            ']' => {
                i += 2;
                while (i < frame.len) : (i += 1) {
                    if (frame[i] == 0x07) break;
                    if (frame[i] == 0x1b and i + 1 < frame.len and frame[i + 1] == '\\') {
                        i += 1;
                        break;
                    }
                }
                i += 1;
            },
            // Character set: `0` is DEC line drawing, anything else ends it.
            '(' => {
                if (i + 2 < frame.len) line_drawing = frame[i + 2] == '0';
                i += 3;
            },
            else => i += 2,
        }
    }
}

const Node = struct {
    depth: usize,
    phase: Phase,

    /// Parses `<indent>[completed/total] name`, `<indent>[completed] name` or `<indent>name`.
    fn parse(line: []const u8) ?Node {
        const name_start = std.mem.findNone(u8, line, " ") orelse return null;
        var node: Node = .{
            .depth = name_start / indent,
            .phase = .{ .name = line[name_start..], .completed = 0, .total = 0 },
        };
        const rest = node.phase.name;
        if (rest[0] != '[') return node;
        const close = std.mem.findScalar(u8, rest, ']') orelse return node;
        const counts = rest[1..close];
        if (std.mem.findScalar(u8, counts, '/')) |slash| {
            node.phase.completed = std.fmt.parseInt(u32, counts[0..slash], 10) catch return node;
            node.phase.total = std.fmt.parseInt(u32, counts[slash + 1 ..], 10) catch return node;
        } else {
            node.phase.completed = std.fmt.parseInt(u32, counts, 10) catch return node;
        }
        node.phase.name = std.mem.trimStart(u8, rest[close + 1 ..], " ");
        return node;
    }
};

fn ioctl(io: Io, file: Io.File, code: anytype, arg: ?*anyopaque) !void {
    const result = try io.operate(.{ .device_io_control = .{
        .file = file,
        .code = @intCast(code),
        .arg = arg,
    } });
    if (result.device_io_control < 0) return error.PtyUnavailable;
}

// <sys/ttycom.h>; not in std.
const darwin = struct {
    const TIOCPTYGRANT = 0x20007454;
    const TIOCPTYUNLK = 0x20007452;
    const TIOCPTYGNAME = 0x40807453;
    const TIOCSWINSZ = 0x80087467;
};

fn testLatch(frame: []const u8) !ProgressPty {
    var pty: ProgressPty = .{ .master = undefined, .replica = null };
    try pty.latch(std.testing.allocator, frame);
    return pty;
}

test "phase: last child of the step, with tree glyphs and escapes stripped" {
    const frame = "\x1b[J[0/3] steps\n" ++
        "\x1b(0mq\x1b(B [3] install server exe\n" ++
        "   \x1b(0tq\x1b(B [5530/5535] Linking\n" ++
        "   \x1b(0tq\x1b(B [1619/1620] Code Generation\n" ++
        "   \x1b(0x\x1b(B  \x1b(0mq\x1b(B debug.panicExtra\n" ++
        "   \x1b(0mq\x1b(B [6864] Semantic Analysis\n" ++
        "      \x1b(0mq\x1b(B Io.File.stderr\n" ++
        "\x1b]9;4;1;0\x1b\\\r\x1bM\x1bM";
    var pty = try testLatch(frame);
    defer pty.frame.deinit(std.testing.allocator);

    const p = pty.phase("install server exe").?;
    try std.testing.expectEqualStrings("Semantic Analysis", p.name);
    try std.testing.expectEqual(@as(u32, 6864), p.completed);
    try std.testing.expectEqual(@as(u32, 0), p.total);
    try std.testing.expect(pty.phase("install client") == null);
}

test "phase: total counts and phases without counts" {
    var pty = try testLatch("[0/3] steps\n" ++
        "\x1b(0mq\x1b(B [5] install server exe\n" ++
        "   \x1b(0tq\x1b(B [6287/6291] Linking\n" ++
        "   \x1b(0mq\x1b(B LLVM Emit Object\n");
    defer pty.frame.deinit(std.testing.allocator);

    const p = pty.phase("install server exe").?;
    try std.testing.expectEqualStrings("LLVM Emit Object", p.name);
    try std.testing.expectEqual(@as(u32, 0), p.completed);

    const linking = Node.parse("      [6287/6291] Linking").?;
    try std.testing.expectEqual(@as(usize, 2), linking.depth);
    try std.testing.expectEqualStrings("Linking", linking.phase.name);
    try std.testing.expectEqual(@as(u32, 6291), linking.phase.total);
}

test "feed: latches only the newest complete frame" {
    const gpa = std.testing.allocator;
    var pty: ProgressPty = .{ .master = undefined, .replica = null };
    defer pty.frame.deinit(gpa);

    var r: Io.Reader = .fixed("log line\n" ++
        begin_sync ++ "a\n" ++ end_sync ++
        begin_sync ++ "b\n" ++ end_sync ++
        begin_sync ++ "partial");
    try std.testing.expect(try pty.feed(gpa, &r));
    try std.testing.expectEqualStrings("b\n", pty.frame.items);
    try std.testing.expectEqualStrings(begin_sync ++ "partial", r.buffered());

    try std.testing.expect(!try pty.feed(gpa, &r));
    try std.testing.expectEqualStrings(begin_sync ++ "partial", r.buffered());
}

test open {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var pty = try open(io);
    defer pty.deinit(io, std.testing.allocator);
    try std.testing.expect(try pty.replica.?.isTty(io));
}
