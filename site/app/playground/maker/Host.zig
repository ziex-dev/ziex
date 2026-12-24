// What Zig's Maker needs of its host on WASI, which has no processes or network: `std.Io`
// with child processes the host runs to completion, and downloads. The other side is
// `pages/playground/build/host.zig`; `maker.patch` hooks this in.
const std = @import("std");
const Io = std.Io;
const File = Io.File;
const Child = std.process.Child;

const imports = struct {
    // Runs a NUL-separated command with `stdin`; returns its exit code, or -1 if there's no such program.
    extern "zig_maker_host" fn spawn(argv: [*]const u8, argv_len: usize, env: [*]const u8, env_len: usize, stdin: [*]const u8, stdin_len: usize) i32;
    // Copies up to `len` bytes of the last child's stdout (1) or stderr (2) from `offset`; returns how many.
    extern "zig_maker_host" fn read(stream: u32, offset: usize, ptr: [*]u8, len: usize) usize;
    // Puts the unpacked package in `.zig-cache/tmp/fetch-<n>` and returns `n`, or -1.
    extern "zig_maker_host" fn fetch(url: [*]const u8, url_len: usize) i32;
    // The same for a whole visit, so a suggested fingerprint doesn't change from run to run.
    extern "zig_maker_host" fn seed() u32;
};

pub fn seed() u64 {
    return imports.seed();
}

pub fn fetch(io: Io, url: []const u8) ?Io.Dir {
    const n = imports.fetch(url.ptr, url.len);
    if (n < 0) return null;
    var buffer: [64]u8 = undefined;
    const path = std.mem.print(&buffer, ".zig-cache/tmp/fetch-{d}", .{n}) catch unreachable;
    return Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch null;
}

const gpa = std.heap.wasm_allocator;

var base: Io = undefined;
var vtable: Io.VTable = undefined;

pub fn wrap(io: Io) Io {
    base = io;
    vtable = io.vtable.*;
    vtable.operate = operate;
    vtable.batchAwaitAsync = batchAwaitAsync;
    vtable.batchAwaitConcurrent = batchAwaitConcurrent;
    vtable.fileClose = fileClose;
    vtable.fileWritePositional = fileWritePositional;
    vtable.processSpawn = processSpawn;
    vtable.childWait = childWait;
    vtable.childKill = childKill;
    return .{ .userdata = io.userdata, .vtable = &vtable };
}

// The child's ends of its pipes, as handles no real file has.
const pipe_base = 1 << 24;

fn pipe(stream: u32) File {
    return .{ .handle = pipe_base + @as(File.Handle, @intCast(stream)), .flags = .{ .nonblocking = false } };
}

fn pipeOf(file: File) ?u32 {
    return if (file.handle >= pipe_base) @intCast(file.handle - pipe_base) else null;
}

// It runs when something first waits for it, since its input is written after the spawn.
var child: struct {
    argv: []const u8 = "",
    env: []const u8 = "",
    stdin: std.ArrayList(u8) = .empty,
    stdout: std.process.SpawnOptions.StdIo = .inherit,
    stderr: std.process.SpawnOptions.StdIo = .inherit,
    offsets: [3]usize = @splat(0),
    exit_code: ?i32 = null,
} = .{};

fn processSpawn(_: ?*anyopaque, options: std.process.SpawnOptions) std.process.SpawnError!Child {
    child.stdin.clearRetainingCapacity();
    gpa.free(child.argv);
    gpa.free(child.env);
    var argv: std.ArrayList(u8) = .empty;
    for (options.argv, 0..) |arg, i| {
        if (i > 0) try argv.append(gpa, 0);
        try argv.appendSlice(gpa, arg);
    }
    var env: std.ArrayList(u8) = .empty;
    if (options.environ_map) |map| for (map.keys(), map.values(), 0..) |key, value, i| {
        if (i > 0) try env.append(gpa, 0);
        try env.print(gpa, "{s}={s}", .{ key, value });
    };
    child = .{
        .argv = try argv.toOwnedSlice(gpa),
        .env = try env.toOwnedSlice(gpa),
        .stdin = child.stdin,
        .stdout = options.stdout,
        .stderr = options.stderr,
    };
    return .{
        .id = {},
        .thread_handle = {},
        .stdin = if (options.stdin == .pipe) pipe(0) else null,
        .stdout = if (options.stdout == .pipe) pipe(1) else null,
        .stderr = if (options.stderr == .pipe) pipe(2) else null,
        .request_resource_usage_statistics = false,
    };
}

fn run() i32 {
    if (child.exit_code) |code| return code;
    const code = imports.spawn(child.argv.ptr, child.argv.len, child.env.ptr, child.env.len, child.stdin.items.ptr, child.stdin.items.len);
    child.exit_code = code;
    forward(1, child.stdout, .stdout());
    forward(2, child.stderr, .stderr());
    return code;
}

fn forward(stream: u32, to: std.process.SpawnOptions.StdIo, inherited: File) void {
    const file = switch (to) {
        .file => |file| file,
        .inherit => inherited,
        else => return,
    };
    var buffer: [4096]u8 = undefined;
    while (true) {
        const n = imports.read(stream, child.offsets[stream], &buffer, buffer.len);
        if (n == 0) return;
        child.offsets[stream] += n;
        file.writeStreamingAll(base, buffer[0..n]) catch return;
    }
}

fn childWait(_: ?*anyopaque, c: *Child) Child.WaitError!Child.Term {
    c.id = null;
    const code = run();
    return if (code < 0) .{ .unknown = 0 } else .{ .exited = @truncate(@as(u32, @intCast(code))) };
}

fn childKill(_: ?*anyopaque, c: *Child) void {
    c.id = null;
}

fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    switch (operation) {
        .file_read_streaming => |o| if (pipeOf(o.file)) |stream| {
            _ = run();
            var total: usize = 0;
            for (o.data) |data| {
                const n = imports.read(stream, child.offsets[stream], data.ptr, data.len);
                child.offsets[stream] += n;
                total += n;
                if (n < data.len) break;
            }
            return .{ .file_read_streaming = if (total == 0) error.EndOfStream else total };
        },
        .file_write_streaming => |o| if (pipeOf(o.file) != null) return .{ .file_write_streaming = write(o) },
        else => {},
    }
    return base.vtable.operate(userdata, operation);
}

fn write(o: Io.Operation.FileWriteStreaming) Io.Operation.FileWriteStreaming.Error!usize {
    const before = child.stdin.items.len;
    child.stdin.appendSlice(gpa, o.header) catch return error.SystemResources;
    for (o.data, 1..) |data, i| for (0..if (i == o.data.len) o.splat else 1) |_|
        child.stdin.appendSlice(gpa, data) catch return error.SystemResources;
    return child.stdin.items.len - before;
}

fn fileWritePositional(userdata: ?*anyopaque, file: File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) File.WritePositionalError!usize {
    if (pipeOf(file) != null) return error.Unseekable;
    return base.vtable.fileWritePositional(userdata, file, header, data, splat, offset);
}

fn fileClose(userdata: ?*anyopaque, files: []const File) void {
    for (files) |file| if (pipeOf(file) == null) base.vtable.fileClose(userdata, &.{file});
}

fn batchAwaitConcurrent(userdata: ?*anyopaque, b: *Io.Batch, _: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
    return batchAwaitAsync(userdata, b);
}

fn batchAwaitAsync(userdata: ?*anyopaque, batch: *Io.Batch) Io.Cancelable!void {
    var index = batch.submitted.head;
    while (index != .none) {
        const storage = &batch.storage[index.toIndex()];
        const submission = storage.submission;
        const result = try operate(userdata, submission.operation);
        batch.submitted.head = submission.node.next;
        if (submission.node.next == .none) batch.submitted.tail = .none;
        storage.* = .{ .completion = .{ .node = .{ .next = .none }, .result = result } };
        switch (batch.completed.tail) {
            .none => batch.completed.head = index,
            else => |tail| batch.storage[tail.toIndex()].completion.node.next = index,
        }
        batch.completed.tail = index;
        index = submission.node.next;
    }
}
