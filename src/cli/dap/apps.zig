//! The apps `zx dev` runs, and the debugger for them.
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const App = struct {
    pid: i64,
    // `zx dev`, which stays the same through rebuilds.
    parent: i64,
    exe: []const u8,
    // Where `zx dev` was started.
    cwd: []const u8,
};

pub const Processes = struct {
    pids: []const i64,
    apps: []const App,

    pub fn list(arena: Allocator, io: std.Io) !Processes {
        const result = try std.process.run(arena, io, .{ .argv = &.{ "ps", "-axww", "-o", "pid=,ppid=,args=" } });
        var pids: std.ArrayList(i64) = .empty;
        var apps: std.ArrayList(App) = .empty;
        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        while (lines.next()) |line| {
            const process = parseLine(line) orelse continue;
            try pids.append(arena, process.pid);
            if (!isAppCopy(process.args)) continue;
            const cwd = (workingDir(arena, io, process.pid) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                // It has exited.
                else => continue,
            }) orelse continue;
            const exe = try Dir.path.resolveAlloc(arena, &.{ cwd, process.args });
            Dir.cwd().access(io, exe, .{}) catch continue;
            try apps.append(arena, .{ .pid = process.pid, .parent = process.parent, .exe = exe, .cwd = cwd });
        }
        return .{ .pids = pids.items, .apps = apps.items };
    }

    pub fn isRunning(processes: Processes, pid: i64) bool {
        return std.mem.findScalar(i64, processes.pids, pid) != null;
    }
};

const Process = struct { pid: i64, parent: i64, args: []const u8 };

fn parseLine(line: []const u8) ?Process {
    var parts = std.mem.tokenizeScalar(u8, line, ' ');
    const pid = std.fmt.parseInt(i64, parts.next() orelse return null, 10) catch return null;
    const parent = std.fmt.parseInt(i64, parts.next() orelse return null, 10) catch return null;
    return .{ .pid = pid, .parent = parent, .args = std.mem.trim(u8, parts.rest(), " ") };
}

// `zx dev` runs a copy of the app without arguments: `<cache>/ziex/tmp/<hex>/<name>`.
pub fn isAppCopy(args: []const u8) bool {
    const marker = "ziex/tmp/";
    const at = std.mem.findLast(u8, args, marker) orelse return false;
    if (at > 0 and args[at - 1] != '/') return false;
    const id, const name = std.mem.cutScalar(u8, args[at + marker.len ..], '/') orelse return false;
    if (id.len == 0 or id.len > 8 or name.len == 0) return false;
    for (id) |c| if (!std.ascii.isHex(c)) return false;
    return std.mem.findScalar(u8, name, '/') == null;
}

fn workingDir(arena: Allocator, io: std.Io, pid: i64) !?[]const u8 {
    if (builtin.os.tag == .linux) {
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const len = try Dir.cwd().readLink(io, try arena.print("/proc/{d}/cwd", .{pid}), &buffer);
        return try arena.dupe(u8, buffer[0..len]);
    }
    const result = try std.process.run(arena, io, .{ .argv = &.{ "lsof", "-a", "-p", try arena.print("{d}", .{pid}), "-d", "cwd", "-Fn" } });
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| if (std.mem.cutPrefix(u8, line, "n")) |path| return path;
    return null;
}

pub fn isWithin(path: []const u8, dir: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, path, dir) orelse return false;
    return rest.len == 0 or rest[0] == '/' or std.mem.endsWith(u8, dir, "/");
}

pub fn findLldbDap(arena: Allocator, io: std.Io, environ_map: *const std.process.Environ.Map) !?[]const u8 {
    if (builtin.os.tag == .macos) xcode: {
        const result = std.process.run(arena, io, .{ .argv = &.{ "xcrun", "-f", "lldb-dap" } }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => break :xcode,
        };
        const path = std.mem.trim(u8, result.stdout, " \n");
        if (result.term.eql(.success) and path.len > 0) return path;
    }
    var dirs: std.ArrayList([]const u8) = .empty;
    var path = std.mem.tokenizeScalar(u8, environ_map.get("PATH") orelse "", ':');
    while (path.next()) |dir| try dirs.append(arena, dir);
    try dirs.appendSlice(arena, &.{ "/opt/homebrew/opt/llvm/bin", "/usr/local/opt/llvm/bin" });
    // Distributions add the version: `lldb-dap-20`.
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(arena, "lldb-dap");
    var version: u32 = 40;
    while (version >= 18) : (version -= 1) try names.append(arena, try arena.print("lldb-dap-{d}", .{version}));
    for (names.items) |name| for (dirs.items) |dir| {
        const file = try Dir.path.join(arena, &.{ dir, name });
        Dir.cwd().access(io, file, .{ .execute = true }) catch continue;
        return file;
    };
    return null;
}
