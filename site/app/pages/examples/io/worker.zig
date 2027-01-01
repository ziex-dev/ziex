// Runs in a Web Worker, whose `io` has a file system (OPFS behind sync access
// handles), so plain `std.Io.Dir` works.
const std = @import("std");

const path = "io-example/notes.txt";

/// Appends `line` to the notes file and returns the whole file.
pub fn append(gpa: std.mem.Allocator, io: std.Io, line: []const u8) error{WriteFailed}![]const u8 {
    return appendLine(gpa, io, line) catch |err| {
        std.log.err("append: {t}", .{err});
        return error.WriteFailed;
    };
}

fn appendLine(gpa: std.mem.Allocator, io: std.Io, line: []const u8) ![]const u8 {
    const old = read(gpa, io) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, old);
    try file.file.writeStreamingAll(io, line);
    try file.file.writeStreamingAll(io, "\n");
    try file.replace(io);
    return std.mem.concat(gpa, u8, &.{ old, line, "\n" });
}

pub fn clear(io: std.Io) error{DeleteFailed}!void {
    std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => {
            std.log.err("clear: {t}", .{err});
            return error.DeleteFailed;
        },
    };
}

fn read(gpa: std.mem.Allocator, io: std.Io) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const buf = try gpa.alloc(u8, @intCast(try file.length(io)));
    _ = try file.readPositionalAll(io, buf, 0);
    return buf;
}
