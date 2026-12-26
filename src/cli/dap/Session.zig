/// Passes messages between an editor and lldb-dap, with positions in the app's sources
/// instead of the Zig transpiled from them. When a rebuild restarts the app, a new
/// lldb-dap takes over with the same breakpoints and the editor's session goes on.
const Session = @This();

const std = @import("std");
const context = @import("../shared/context.zig");
const util = @import("../shared/util.zig");
const apps = @import("apps.zig");
const Sources = @import("Sources.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

gpa: Allocator,
io: std.Io,
environ_map: *const std.process.Environ.Map,
// What is needed again after a rebuild, and the current app.
arena_instance: std.heap.ArenaAllocator,
lldb_dap: []const u8,
client: *std.Io.Writer,
client_seq: i64 = 0,
// Not the editor's: some count from 0, where lldb-dap exits.
lldb_seq: i64 = 0,

// Guards everything here: the editor is read on one thread and lldb-dap on another.
mutex: std.Io.Mutex = .init,
state: enum { starting, running, restarting } = .starting,
stopping: bool = false,
child: ?std.process.Child = null,
thread: ?std.Thread = null,
app: ?apps.App = null,
sources: Sources = .{},
// Requests of the editor that lldb-dap has yet to answer, by the `seq` it got.
pending: std.array_hash_map.Auto(i64, []const u8) = .empty,
stopped_thread: ?i64 = null,

initialize: []const u8 = "{}",
attach: []const u8 = "{}",
function_breakpoints: ?[]const u8 = null,
exception_breakpoints: ?[]const u8 = null,
breakpoints: std.array_hash_map.String(Breakpoints) = .empty,
// Counts changes to the breakpoints.
breakpoints_version: usize = 0,
next_id: i64 = 1,
// The editor's ids of breakpoints by those of the current lldb-dap, which each count from 1.
ids: std.array_hash_map.Auto(i64, i64) = .empty,
terminated: bool = false,

const Breakpoints = struct {
    // The editor's arguments of `setBreakpoints`.
    arguments: []const u8,
    // As the editor knows them.
    ids: []const i64 = &.{},
};

// The length ends a slice, not a zero.
const string_summary =
    \\?type summary add -x "^\[(:0)?\](const )?u8$" -o "
++ "p=valobj.GetNonSyntheticValue();" ++
    "n=p.GetChildMemberWithName('len').GetValueAsUnsigned();" ++
    "e=lldb.SBError();" ++
    "b=valobj.GetProcess().ReadMemory(p.GetChildMemberWithName('ptr').GetValueAsUnsigned(),min(n,1024),e) if n else b'';" ++
    "return '\\\"'+b.decode('utf-8','replace')+('\\\"' if n<=1024 else '\\\"...') if e.Success() else None\"";

pub fn init(ctx: context.Invocation, lldb_dap: []const u8) Session {
    return .{
        .gpa = ctx.allocator,
        .io = ctx.app.io,
        .environ_map = ctx.app.environ_map,
        .arena_instance = .init(ctx.allocator),
        .lldb_dap = lldb_dap,
        .client = ctx.writer,
    };
}

// Null at the end of the stream.
pub fn readMessage(gpa: Allocator, r: *std.Io.Reader) !?[]u8 {
    var length: ?usize = null;
    while (true) {
        const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return null,
            else => |e| return e,
        };
        const header = std.mem.trimEnd(u8, line, "\r\n");
        if (header.len == 0) break;
        const name, const value = std.mem.cutScalar(u8, header, ':') orelse return error.InvalidHeader;
        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) length = try std.fmt.parseInt(usize, std.mem.trim(u8, value, " "), 10);
    }
    return try r.readAllocAll(gpa, length orelse return error.InvalidHeader);
}

// The editor is gone: the app goes on without the debugger.
pub fn close(session: *Session) noreturn {
    session.mutex.lockUncancelable(session.io);
    if (session.child != null and session.state == .running and !session.stopping) {
        session.stopping = true;
        var arena_instance: std.heap.ArenaAllocator = .init(session.gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        if (toValue(arena, .{ .terminateDebuggee = false })) |arguments| {
            _ = session.requestOwn(arena, "disconnect", arguments) catch {};
        } else |_| {}
        // The thread exits the process once lldb-dap is done.
        session.mutex.unlock(session.io);
        session.io.sleep(.fromMilliseconds(3000), .awake) catch {};
        session.mutex.lockUncancelable(session.io);
    }
    session.exit();
}

fn exit(session: *Session) noreturn {
    if (session.child) |*child| child.kill(session.io);
    std.process.exit(0);
}

pub fn fromClient(session: *Session, text: []const u8) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(session.gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var message = try std.json.parseFromSliceLeaky(Value, arena, text, .{});

    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    if (!std.mem.eql(u8, string(message, "type") orelse "", "request")) return session.writeLldb(text);
    session.request(arena, &message) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => |e| return e,
        error.LldbDapNotFound => try session.fail(arena, message, "lldb-dap was not found. Install LLDB 18 or later, or pass its path with --lldb-dap."),
        error.AppNotFound => try session.fail(arena, message, "No running Ziex app was found. Start it with `zx dev` first."),
        error.SeveralApps => try session.fail(arena, message, "`zx dev` runs several apps. Set `cwd` to where the one to debug was started, or `pid` to its process."),
        else => |e| try session.fail(arena, message, try arena.print("{t}", .{e})),
    };
}

const Command = enum {
    initialize,
    attach,
    setBreakpoints,
    setFunctionBreakpoints,
    setExceptionBreakpoints,
    evaluate,
    threads,
    disconnect,
    terminate,
    @"continue",
    next,
    stepIn,
    stepOut,
    cancel,
    other,
};

fn request(session: *Session, arena: Allocator, message: *Value) !void {
    const kept = session.arena_instance.allocator();
    const command = std.meta.stringToEnum(Command, string(message.*, "command") orelse "") orelse .other;
    const arguments = message.object.get("arguments") orelse Value{ .object = .empty };
    const original = try std.json.Stringify.valueAlloc(arena, message.*, .{});
    switch (command) {
        .initialize => {
            // Some versions of lldb-dap insist on what is optional.
            var filled: Value = .{ .object = try arguments.object.clone(arena) };
            for ([_][2][]const u8{ .{ "adapterID", "ziex" }, .{ "pathFormat", "path" } }) |default| {
                if (!filled.object.contains(default[0])) try filled.object.put(arena, default[0], .{ .string = default[1] });
            }
            try message.object.put(arena, "arguments", filled);
            session.initialize = try std.json.Stringify.valueAlloc(kept, filled, .{});
            try session.spawn();
            session.thread = try std.Thread.spawn(.{}, readLldb, .{session});
        },
        .attach => {
            session.attach = try std.json.Stringify.valueAlloc(kept, arguments, .{});
            try session.findApp(kept, arguments);
            session.state = .running;
            try message.object.put(arena, "arguments", try session.attachArguments(arena));
        },
        .setBreakpoints => {
            const path = sourcePath(arguments) orelse "";
            const entry = try session.breakpoints.getOrPut(kept, path);
            if (!entry.found_existing) entry.key_ptr.* = try kept.dupe(u8, path);
            const ids = if (entry.found_existing) entry.value_ptr.ids else &.{};
            entry.value_ptr.* = .{ .arguments = try std.json.Stringify.valueAlloc(kept, arguments, .{}), .ids = ids };
            session.breakpoints_version += 1;
            if (session.state == .restarting) return session.respondUnverified(arena, message.*, entry.value_ptr);
            try message.object.put(arena, "arguments", try session.generatedBreakpoints(arena, arguments));
        },
        .setFunctionBreakpoints => {
            session.function_breakpoints = try std.json.Stringify.valueAlloc(kept, arguments, .{});
            session.breakpoints_version += 1;
        },
        .setExceptionBreakpoints => {
            session.exception_breakpoints = try std.json.Stringify.valueAlloc(kept, arguments, .{});
            session.breakpoints_version += 1;
        },
        .evaluate => if (string(arguments, "expression")) |expression| {
            // Editors without a parser for the language may take a declaration's colon along.
            const hovers = std.mem.eql(u8, string(arguments, "context") orelse "", "hover");
            if (hovers) try message.object.getPtr("arguments").?.object.put(arena, "expression", .{ .string = std.mem.trim(u8, expression, " :;,") });
        },
        .disconnect, .terminate => {
            // Some editors send both.
            if (session.stopping) return session.respond(arena, message.*, .{ .success = true });
            session.stopping = true;
            if (session.child == null or session.state == .restarting) {
                try session.respond(arena, message.*, .{ .success = true });
                try session.event(arena, "terminated", .{});
                session.exit();
            }
            // The app belongs to `zx dev`; lldb-dap doesn't have `terminate`.
            if (command == .terminate) {
                try message.object.put(arena, "command", .{ .string = "disconnect" });
                try message.object.put(arena, "arguments", try toValue(arena, .{ .terminateDebuggee = false }));
            }
        },
        .@"continue", .next, .stepIn, .stepOut => session.stopped_thread = null,
        .cancel => if (integer(arguments, "requestId")) |id| {
            var pending = session.pending.iterator();
            while (pending.next()) |entry| {
                const other = try std.json.parseFromSliceLeaky(Value, arena, entry.value_ptr.*, .{});
                if (integer(other, "seq") == id) try message.object.getPtr("arguments").?.object.put(arena, "requestId", .{ .integer = entry.key_ptr.* });
            }
        },
        .threads, .other => {},
    }
    if (session.state == .restarting) return switch (command) {
        .threads => session.respond(arena, message.*, .{ .success = true, .body = .{ .threads = &[0]u8{} } }),
        .setFunctionBreakpoints, .setExceptionBreakpoints => session.respond(arena, message.*, .{ .success = true, .body = .{ .breakpoints = &[0]u8{} } }),
        else => session.fail(arena, message.*, "The app is being rebuilt."),
    };
    if (session.child == null) return error.LldbDapNotRunning;
    try session.pass(arena, message, original);
}

// `original` is the request as the editor knows it.
fn pass(session: *Session, arena: Allocator, message: *Value, original: []const u8) !void {
    const kept = try session.gpa.dupe(u8, original);
    errdefer session.gpa.free(kept);
    session.lldb_seq += 1;
    try session.pending.put(session.gpa, session.lldb_seq, kept);
    try message.object.put(arena, "seq", .{ .integer = session.lldb_seq });
    try session.writeLldb(try std.json.Stringify.valueAlloc(arena, message.*, .{}));
}

fn spawn(session: *Session) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(session.gpa);
    defer arena_instance.deinit();
    if (session.lldb_dap.len == 0) {
        const found = try apps.findLldbDap(arena_instance.allocator(), session.io, session.environ_map) orelse return error.LldbDapNotFound;
        session.lldb_dap = try session.arena_instance.allocator().dupe(u8, found);
    }
    session.child = std.process.spawn(session.io, .{
        .argv = &.{session.lldb_dap},
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.LldbDapNotFound,
        else => |e| return e,
    };
}

fn findApp(session: *Session, arena: Allocator, arguments: Value) !void {
    const running = (try apps.Processes.list(arena, session.io)).apps;
    if (running.len == 0) return error.AppNotFound;
    if (integer(arguments, "pid")) |pid| {
        for (running) |app| if (app.pid == pid) return session.setApp(arena, app);
        return error.AppNotFound;
    }
    const cwd = string(arguments, "cwd") orelse try std.process.currentPathAlloc(session.io, arena);
    var found: ?apps.App = null;
    for (running) |app| {
        if (!apps.isWithin(app.cwd, cwd) and !apps.isWithin(cwd, app.cwd)) continue;
        if (found != null) return error.SeveralApps;
        found = app;
    }
    if (found == null and running.len > 1) return error.SeveralApps;
    try session.setApp(arena, found orelse running[0]);
}

fn setApp(session: *Session, arena: Allocator, app: apps.App) !void {
    session.app = app;
    const manifest = try std.Io.Dir.path.join(arena, &.{ app.cwd, "zig-out", "manifest", "app.zon" });
    const dir = try util.resolveTranspileDir(session.io, arena, manifest);
    session.sources = if (dir.len == 0) .{} else try .load(arena, session.io, try std.Io.Dir.path.resolveAlloc(arena, &.{ app.cwd, dir }), app.cwd);
}

fn attachArguments(session: *Session, arena: Allocator) !Value {
    const arguments = try std.json.parseFromSliceLeaky(Value, arena, session.attach, .{});
    var init_commands: std.ArrayList(Value) = .empty;
    try init_commands.append(arena, .{ .string = string_summary });
    var post_run_commands: std.ArrayList(Value) = .empty;
    // How `zx dev` stops the app for a rebuild.
    try post_run_commands.append(arena, .{ .string = "?process handle -n false -p true -s false SIGTERM SIGKILL SIGINT SIGPIPE" });
    if (array(arguments, "initCommands")) |items| try init_commands.appendSlice(arena, items);
    if (array(arguments, "postRunCommands")) |items| try post_run_commands.appendSlice(arena, items);
    return toValue(arena, .{
        .pid = session.app.?.pid,
        .program = session.app.?.exe,
        .stopOnEntry = false,
        .initCommands = init_commands.items,
        .postRunCommands = post_run_commands.items,
    });
}

fn sourcePath(arguments: Value) ?[]const u8 {
    return string(arguments.object.get("source") orelse return null, "path");
}

fn generatedBreakpoints(session: *Session, arena: Allocator, arguments: Value) !Value {
    const file = session.sources.by_source.get(sourcePath(arguments) orelse return arguments) orelse return arguments;
    var result: Value = .{ .object = try arguments.object.clone(arena) };
    try result.object.put(arena, "source", try toValue(arena, .{ .path = file.generated, .name = std.Io.Dir.path.basename(file.generated) }));
    if (array(arguments, "breakpoints")) |items| for (items) |*item| {
        const line: u64 = @intCast(integer(item.*, "line") orelse continue);
        try item.object.put(arena, "line", .{ .integer = @intCast(file.map.toGeneratedLine(line) orelse line) });
        // A column is one in the .zx.
        _ = item.object.orderedRemove("column");
    };
    if (array(arguments, "lines")) |items| for (items) |*item| {
        if (item.* != .integer) continue;
        const line: u64 = @intCast(item.integer);
        item.* = .{ .integer = @intCast(file.map.toGeneratedLine(line) orelse line) };
    };
    return result;
}

// While the app is rebuilt; `breakpoint` events follow once it runs.
fn respondUnverified(session: *Session, arena: Allocator, message: Value, saved: *Breakpoints) !void {
    const items = array(message.object.get("arguments").?, "breakpoints") orelse &.{};
    const ids = try session.arena_instance.allocator().alloc(i64, items.len);
    const result = try arena.alloc(struct { id: i64, verified: bool, line: ?i64 }, items.len);
    for (ids, result, items) |*id, *breakpoint, item| {
        id.* = session.next_id;
        session.next_id += 1;
        breakpoint.* = .{ .id = id.*, .verified = false, .line = integer(item, "line") };
    }
    saved.ids = ids;
    try session.respond(arena, message, .{ .success = true, .body = .{ .breakpoints = result } });
}

const Lldb = struct {
    buffer: [16 * 1024]u8 = undefined,
    reader: std.Io.File.Reader = undefined,

    fn open(lldb: *Lldb, session: *Session) void {
        lldb.reader = session.child.?.stdout.?.readerStreaming(session.io, &lldb.buffer);
    }
};

fn readLldb(session: *Session) void {
    var lldb: Lldb = .{};
    lldb.open(session);
    session.forward(&lldb) catch |err| switch (err) {
        // The editor is gone.
        error.WriteFailed => {},
        else => std.log.err("debugger: {t}", .{err}),
    };

    session.mutex.lockUncancelable(session.io);
    var arena_instance: std.heap.ArenaAllocator = .init(session.gpa);
    const arena = arena_instance.allocator();
    session.failPending(arena, "lldb-dap has exited.") catch {};
    if (!session.terminated) session.event(arena, "terminated", .{}) catch {};
    session.exit();
}

// Until the session is over.
fn forward(session: *Session, lldb: *Lldb) !void {
    while (true) {
        const text = try readMessage(session.gpa, &lldb.reader.interface) orelse return;
        defer session.gpa.free(text);
        session.fromLldb(text) catch |err| switch (err) {
            error.AppExited => if (!try session.reattach(lldb)) return,
            else => |e| return e,
        };
    }
}

fn fromLldb(session: *Session, text: []const u8) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(session.gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var message = try std.json.parseFromSliceLeaky(Value, arena, text, .{});

    session.mutex.lockUncancelable(session.io);
    defer session.mutex.unlock(session.io);
    const kind = string(message, "type") orelse "";
    if (std.mem.eql(u8, kind, "event")) {
        const name = string(message, "event") orelse "";
        const body = message.object.get("body") orelse Value.null;
        if (!session.stopping) {
            if (std.mem.eql(u8, name, "exited")) return;
            if (std.mem.eql(u8, name, "terminated")) return error.AppExited;
        }
        if (std.mem.eql(u8, name, "terminated")) session.terminated = true;
        if (std.mem.eql(u8, name, "stopped")) session.stopped_thread = integer(body, "threadId");
        if (std.mem.eql(u8, name, "continued")) session.stopped_thread = null;
        try session.toEditorIds(body);
    } else if (std.mem.eql(u8, kind, "response")) {
        const seq = integer(message, "request_seq") orelse 0;
        const pending = session.pending.fetchSwapRemove(seq) orelse return;
        defer session.gpa.free(pending.value);
        const original = try std.json.parseFromSliceLeaky(Value, arena, pending.value, .{});
        try message.object.put(arena, "request_seq", original.object.get("seq") orelse .{ .integer = 0 });
        try message.object.put(arena, "command", original.object.get("command").?);
        if (message.object.get("body")) |body| try session.toEditorIds(body);
        switch (std.meta.stringToEnum(Command, string(original, "command") orelse "") orelse .other) {
            .initialize => if (message.object.getPtr("body")) |body| if (body.* == .object) {
                // These have positions that aren't translated.
                for ([_][]const u8{ "supportsBreakpointLocationsRequest", "supportsGotoTargetsRequest", "supportsStepInTargetsRequest" }) |name| {
                    try body.object.put(arena, name, .{ .bool = false });
                }
            },
            .attach => if (message.object.get("success")) |success| {
                if (success == .bool and !success.bool) session.stopping = true;
            },
            .setBreakpoints => if (session.breakpoints.getPtr(sourcePath(original.object.get("arguments").?) orelse "")) |saved| {
                saved.ids = try session.breakpointIds(message);
            },
            .evaluate => if (try dereferenced(arena, original, message)) |found| {
                var retry = found;
                return session.pass(arena, &retry, try std.json.Stringify.valueAlloc(arena, retry, .{}));
            },
            else => {},
        }
    }
    if (message.object.getPtr("body")) |body| try session.toSource(arena, body);
    try session.send(arena, &message);
}

fn breakpointIds(session: *Session, response: Value) ![]const i64 {
    const items = array(response.object.get("body") orelse return &.{}, "breakpoints") orelse return &.{};
    const ids = try session.arena_instance.allocator().alloc(i64, items.len);
    for (ids, items) |*id, item| id.* = integer(item, "id") orelse 0;
    return ids;
}

fn toEditorIds(session: *Session, body: Value) !void {
    if (body != .object) return;
    if (body.object.getPtr("breakpoint")) |breakpoint| try session.toEditorId(breakpoint);
    if (array(body, "breakpoints")) |items| for (items) |*item| try session.toEditorId(item);
    if (array(body, "hitBreakpointIds")) |items| for (items) |*item| {
        if (item.* == .integer) item.integer = try session.editorId(item.integer);
    };
}

fn toEditorId(session: *Session, breakpoint: *Value) !void {
    if (breakpoint.* != .object) return;
    const id = breakpoint.object.getPtr("id") orelse return;
    if (id.* == .integer) id.integer = try session.editorId(id.integer);
}

fn editorId(session: *Session, id: i64) !i64 {
    const entry = try session.ids.getOrPut(session.gpa, id);
    if (!entry.found_existing) {
        entry.value_ptr.* = session.next_id;
        session.next_id += 1;
    }
    return entry.value_ptr.*;
}

// Zig has `.` for a field behind a pointer too, where LLDB wants `->`.
fn dereferenced(arena: Allocator, original: Value, response: Value) !?Value {
    const detail = if (response.object.get("body")) |body| if (body == .object) body.object.get("error") else null else null;
    const message = string(response, "message") orelse string(detail orelse .null, "format") orelse return null;
    const marker = ": member reference type ";
    const at = std.mem.find(u8, message, marker) orelse return null;
    if (std.mem.find(u8, message[at..], "is a pointer") == null) return null;
    const column_start = (std.mem.findScalarLast(u8, message[0..at], ':') orelse return null) + 1;
    const column = std.fmt.parseInt(usize, message[column_start..at], 10) catch return null;

    const arguments = original.object.get("arguments").?;
    const expression = string(arguments, "expression") orelse return null;
    const dot = std.mem.findScalarLast(u8, expression[0..@min(column, expression.len)], '.') orelse return null;
    var copy: Value = .{ .object = try arguments.object.clone(arena) };
    try copy.object.put(arena, "expression", .{ .string = try arena.print("{s}->{s}", .{ expression[0..dot], expression[dot + 1 ..] }) });
    var retry: Value = .{ .object = try original.object.clone(arena) };
    try retry.object.put(arena, "arguments", copy);
    return retry;
}

fn toSource(session: *const Session, arena: Allocator, value: *Value) !void {
    switch (value.*) {
        .array => |items| for (items.items) |*item| try session.toSource(arena, item),
        .object => |*object| {
            // Disassembly has a `location`.
            for ([_][]const u8{ "source", "location" }) |key| {
                const source = object.getPtr(key) orelse continue;
                const found = session.sources.toSource(string(source.*, "path") orelse continue, .{
                    .line = @intCast(integer(value.*, "line") orelse 1),
                    .column = @intCast(integer(value.*, "column") orelse 0),
                }) orelse continue;
                try source.object.put(arena, "path", .{ .string = found.path });
                try source.object.put(arena, "name", .{ .string = std.Io.Dir.path.basename(found.path) });
                if (object.getPtr("line")) |line| line.* = .{ .integer = @intCast(found.position.line) };
                if (object.getPtr("column")) |column| column.* = .{ .integer = @intCast(found.position.column) };
                _ = object.orderedRemove("endLine");
                _ = object.orderedRemove("endColumn");
            }
            for (object.values()) |*item| try session.toSource(arena, item);
        },
        else => {},
    }
}

// Waits for `zx dev` to run the app again. False when the session is over.
fn reattach(session: *Session, lldb: *Lldb) !bool {
    {
        session.mutex.lockUncancelable(session.io);
        defer session.mutex.unlock(session.io);
        var arena_instance: std.heap.ArenaAllocator = .init(session.gpa);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        session.state = .restarting;
        session.child.?.kill(session.io);
        session.child = null;
        try session.failPending(arena, "The app is being rebuilt.");
        if (session.stopped_thread) |id| try session.event(arena, "continued", .{ .threadId = id, .allThreadsContinued = true });
        session.stopped_thread = null;
    }
    while (true) {
        var arena_instance: std.heap.ArenaAllocator = .init(session.gpa);
        defer arena_instance.deinit();
        const processes: apps.Processes = try .list(arena_instance.allocator(), session.io);
        const last = session.app.?;
        const next = for (processes.apps) |app| {
            if (app.parent == last.parent and app.pid != last.pid) break app;
        } else {
            if (!processes.isRunning(last.parent)) return false;
            try session.io.sleep(.fromMilliseconds(200), .awake);
            continue;
        };
        session.handshake(lldb, next) catch |err| switch (err) {
            // Rebuilt again meanwhile, or it crashed.
            error.AppExited => {
                session.mutex.lockUncancelable(session.io);
                defer session.mutex.unlock(session.io);
                session.state = .restarting;
                if (session.child) |*child| child.kill(session.io);
                session.child = null;
                continue;
            },
            else => |e| return e,
        };
        return true;
    }
}

// What the editor did at the start, for a new lldb-dap.
fn handshake(session: *Session, lldb: *Lldb, app: apps.App) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(session.gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    var seq: i64 = undefined;
    {
        session.mutex.lockUncancelable(session.io);
        defer session.mutex.unlock(session.io);
        const kept = session.arena_instance.allocator();
        try session.setApp(kept, .{ .pid = app.pid, .parent = app.parent, .exe = try kept.dupe(u8, app.exe), .cwd = try kept.dupe(u8, app.cwd) });
        try session.spawn();
        lldb.open(session);
        session.ids.clearRetainingCapacity();
        seq = try session.requestOwn(arena, "initialize", try std.json.parseFromSliceLeaky(Value, arena, session.initialize, .{}));
    }
    _ = try session.await(arena, lldb, .{ .response = seq });
    {
        session.mutex.lockUncancelable(session.io);
        defer session.mutex.unlock(session.io);
        _ = try session.requestOwn(arena, "attach", try session.attachArguments(arena));
    }
    _ = try session.await(arena, lldb, .initialized);

    var changes: std.ArrayList(Value) = .empty;
    while (true) {
        session.mutex.lockUncancelable(session.io);
        const version = session.breakpoints_version;
        const saved = try session.breakpoints.clone(arena);
        const functions = session.function_breakpoints;
        const exceptions = session.exception_breakpoints;
        session.mutex.unlock(session.io);

        changes.clearRetainingCapacity();
        for (saved.values()) |breakpoints| {
            const arguments = try std.json.parseFromSliceLeaky(Value, arena, breakpoints.arguments, .{});
            const response = try session.exchange(arena, lldb, "setBreakpoints", try session.generatedBreakpoints(arena, arguments));
            const items = array(response.object.get("body") orelse continue, "breakpoints") orelse continue;
            session.mutex.lockUncancelable(session.io);
            defer session.mutex.unlock(session.io);
            for (items[0..@min(items.len, breakpoints.ids.len)], breakpoints.ids[0..@min(items.len, breakpoints.ids.len)]) |*item, id| {
                if (integer(item.*, "id")) |own| try session.ids.put(session.gpa, own, id);
                try session.toSource(arena, item);
                try item.object.put(arena, "id", .{ .integer = id });
                try changes.append(arena, item.*);
            }
        }
        if (functions) |arguments| _ = try session.exchange(arena, lldb, "setFunctionBreakpoints", try std.json.parseFromSliceLeaky(Value, arena, arguments, .{}));
        if (exceptions) |arguments| _ = try session.exchange(arena, lldb, "setExceptionBreakpoints", try std.json.parseFromSliceLeaky(Value, arena, arguments, .{}));

        session.mutex.lockUncancelable(session.io);
        defer session.mutex.unlock(session.io);
        if (session.breakpoints_version != version) continue;
        for (changes.items) |breakpoint| try session.event(arena, "breakpoint", .{ .reason = "changed", .breakpoint = breakpoint });
        session.state = .running;
        _ = try session.requestOwn(arena, "configurationDone", .{ .object = .empty });
        return;
    }
}

fn exchange(session: *Session, arena: Allocator, lldb: *Lldb, command: []const u8, arguments: Value) !Value {
    const seq = seq: {
        session.mutex.lockUncancelable(session.io);
        defer session.mutex.unlock(session.io);
        break :seq try session.requestOwn(arena, command, arguments);
    };
    return session.await(arena, lldb, .{ .response = seq });
}

fn requestOwn(session: *Session, arena: Allocator, command: []const u8, arguments: Value) !i64 {
    session.lldb_seq += 1;
    try session.writeLldb(try std.json.Stringify.valueAlloc(arena, .{
        .seq = session.lldb_seq,
        .type = "request",
        .command = command,
        .arguments = arguments,
    }, .{}));
    return session.lldb_seq;
}

fn await(session: *Session, arena: Allocator, lldb: *Lldb, wanted: union(enum) { response: i64, initialized }) !Value {
    while (true) {
        const text = try readMessage(arena, &lldb.reader.interface) orelse return error.AppExited;
        const message = try std.json.parseFromSliceLeaky(Value, arena, text, .{});
        switch (wanted) {
            .response => |seq| if (integer(message, "request_seq") == seq) return message,
            .initialized => {
                if (std.mem.eql(u8, string(message, "event") orelse "", "initialized")) return message;
                // Attaching failed.
                if (message.object.get("success")) |success| if (success == .bool and !success.bool) return error.AppExited;
            },
        }
        try session.fromLldb(text);
    }
}

fn failPending(session: *Session, arena: Allocator, reason: []const u8) !void {
    for (session.pending.values()) |text| {
        defer session.gpa.free(text);
        try session.fail(arena, try std.json.parseFromSliceLeaky(Value, arena, text, .{}), reason);
    }
    session.pending.clearRetainingCapacity();
}

fn fail(session: *Session, arena: Allocator, message: Value, reason: []const u8) !void {
    try session.respond(arena, message, .{
        .success = false,
        .message = reason,
        .body = .{ .@"error" = .{ .id = 1, .format = reason, .showUser = true } },
    });
}

fn respond(session: *Session, arena: Allocator, message: Value, result: anytype) !void {
    var response = try toValue(arena, result);
    try response.object.put(arena, "type", .{ .string = "response" });
    try response.object.put(arena, "request_seq", message.object.get("seq") orelse .{ .integer = 0 });
    try response.object.put(arena, "command", message.object.get("command") orelse .{ .string = "" });
    try session.send(arena, &response);
}

fn event(session: *Session, arena: Allocator, name: []const u8, body: anytype) !void {
    var message = try toValue(arena, .{ .type = "event", .event = name, .body = body });
    try session.send(arena, &message);
}

fn send(session: *Session, arena: Allocator, message: *Value) !void {
    session.client_seq += 1;
    try message.object.put(arena, "seq", .{ .integer = session.client_seq });
    const text = try std.json.Stringify.valueAlloc(arena, message.*, .{});
    try session.client.print("Content-Length: {d}\r\n\r\n{s}", .{ text.len, text });
    try session.client.flush();
}

fn writeLldb(session: *Session, text: []const u8) !void {
    const child = if (session.child) |child| child else return;
    var header: [48]u8 = undefined;
    // When it has exited, the thread that reads from it notices.
    child.stdin.?.writeStreamingAll(session.io, std.mem.print(&header, "Content-Length: {d}\r\n\r\n", .{text.len}) catch unreachable) catch return;
    child.stdin.?.writeStreamingAll(session.io, text) catch return;
}

fn toValue(arena: Allocator, value: anytype) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, try std.json.Stringify.valueAlloc(arena, value, .{}), .{});
}

fn string(value: Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

// Editors may have a `pid` as a string.
fn integer(value: Value, key: []const u8) ?i64 {
    if (value != .object) return null;
    return switch (value.object.get(key) orelse return null) {
        .integer => |n| n,
        .string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}

fn array(value: Value, key: []const u8) ?[]Value {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return if (field == .array) field.array.items else null;
}
