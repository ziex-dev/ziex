const std = @import("std");
const zx = @import("zx");
const js = zx.client.js;
const wasi = @import("kit").wasi;
const tpl = @import("templates.zig");
const assets = @import("assets.zig");
const host = @import("build/host.zig");

const Node = wasi.Node;
const gpa = zx.allocator;

pub const File = tpl.File;

// A static file by its URL path.
pub const Asset = struct { path: []const u8, data: []const u8 };

/// The build's log, and both sides' wasm when it worked.
pub const Built = struct {
    ok: bool,
    log: []const u8,
    ssr: []const u8 = "",
    client: []const u8 = "",
    assets: []const Asset = &.{},
};

/// Runs the `zig build` of `files`, which compiles both sides of the app.
pub fn build(a: std.mem.Allocator, files: []const File) !Built {
    var log: std.Io.Writer.Allocating = .init(a);
    const w = &log.writer;
    for (files) |f| if (std.mem.endsWith(u8, f.name, ".zx") and std.mem.trim(u8, f.content, &std.ascii.whitespace).len == 0) {
        try w.print("{s} is empty. Add code or remove the file.\n", .{f.name});
        return .{ .ok = false, .log = log.written() };
    };
    assets.loadAll() catch |err| {
        try w.print("Couldn't load the compiler ({t})\n", .{err});
        return .{ .ok = false, .log = log.written() };
    };
    const out = run(a, w, files) catch |err| switch (err) {
        error.BuildFailed => return .{ .ok = false, .log = log.written() },
        else => {
            try w.print("\nBuild stopped ({t})\n", .{err});
            return .{ .ok = false, .log = log.written() };
        },
    };
    return .{ .ok = true, .log = log.written(), .ssr = out.ssr, .client = out.client, .assets = out.assets };
}

pub const Output = struct { ssr: []const u8, client: []const u8, assets: []const Asset };

fn run(a: std.mem.Allocator, w: *std.Io.Writer, files: []const File) !Output {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The project as zig sees it: the user's files, and defaults for what they left out.
    const project = try Node.newDir(arena);
    for (files) |f| try project.writePath(f.name, f.content);
    for (tpl.defaults) |f| if (project.readPath(f.name) == null) try project.writePath(f.name, f.content);
    const out = try host.build(arena, project, w);
    const kept = try a.alloc(Asset, out.assets.len);
    for (out.assets, kept) |asset, *k| k.* = .{ .path = try a.dupe(u8, asset.path), .data = try a.dupe(u8, asset.data) };
    return .{ .ssr = try a.dupe(u8, out.ssr), .client = try a.dupe(u8, out.client), .assets = kept };
}

/// zig's errors as `zx diagnose --format zig` puts them: at the `.zx` locations. zig's
/// own log when there's nothing it can read.
pub fn diagnose(arena: std.mem.Allocator, project: *Node, log: []const u8) ![]const u8 {
    var p = try wasi.Process.init(&.{ "zx", "diagnose", "--format", "zig" }, &.{.{ .name = ".", .dir = project }});
    defer p.deinit();
    p.stdin = log;
    const ran = try wasi.run(&p, assets.zx_module, .{});
    if (!ran or p.exit_code != 0 or std.mem.trim(u8, p.stdout(), &std.ascii.whitespace).len == 0) return log;
    return try arena.dupe(u8, p.stdout());
}

// The build log, one line of steps (the playground's output renders the colors).
pub fn step(comptime name: []const u8) []const u8 {
    return "\x1b[2m" ++ name ++ "\x1b[0m ";
}
pub const done = "\x1b[32m{f}\x1b[0m";
pub const sep = "\x1b[2m · \x1b[0m";
pub const failed = "\x1b[31mfailed\x1b[0m\n";

pub fn orDefault(s: []const u8, default: []const u8) []const u8 {
    return if (std.mem.trim(u8, s, &std.ascii.whitespace).len == 0) default else s;
}

pub const Timer = struct {
    last: f64,

    pub fn start() Timer {
        return .{ .last = nowMs() };
    }

    const Lap = struct {
        ms: f64,
        pub fn format(l: Lap, w: *std.Io.Writer) std.Io.Writer.Error!void {
            if (l.ms >= 1000) return w.print("{d:.1}s", .{l.ms / 1000});
            return w.print("{d:.0}ms", .{l.ms});
        }
    };

    pub fn lap(t: *Timer) Lap {
        const n = nowMs();
        defer t.last = n;
        return .{ .ms = n - t.last };
    }
};

fn nowMs() f64 {
    const perf = js.global.get(js.Object, "performance") catch return 0;
    defer perf.deinit();
    return perf.call(f64, "now", .{}) catch 0;
}
