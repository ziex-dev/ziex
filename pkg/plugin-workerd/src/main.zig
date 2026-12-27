const std = @import("std");
const builtin = @import("builtin");
const options = @import("options");

const Child = std.process.Child;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;

    if (!@hasDecl(options, "workerd")) {
        std.log.err("workerd has no build for this host", .{});
        std.process.exit(1);
    }
    const cwd = std.Io.Dir.cwd();
    const workerd = try cwd.realPathFileAlloc(io, options.workerd, arena);
    const config = cwd.realPathFileAlloc(io, options.config, arena) catch |err| {
        std.log.err("{s}: {t}", .{ options.config, err });
        std.process.exit(1);
    };
    if (@hasDecl(options, "esbuild") and env.get("WORKERD_ESBUILD") == null) {
        try env.put("WORKERD_ESBUILD", try cwd.realPathFileAlloc(io, options.esbuild, arena));
    }

    // workerd refuses to start with both of its telemetry outputs set.
    if (env.get("WORKERD_OTEL") != null and env.get("ZIEX_INNER_PORT") != null) _ = env.swapRemove("OTEL_EXPORTER_OTLP_ENDPOINT");

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ workerd, "serve", "--experimental" });

    // Set by `zx dev`, whose proxy owns the port the user opens.
    const inner_port = env.get("ZIEX_INNER_PORT");
    const port = inner_port orelse env.get("PORT") orelse "3000";
    const host = if (inner_port != null) "127.0.0.1" else env.get("HOST") orelse "0.0.0.0";
    try argv.appendSlice(arena, &.{ "--socket-addr", try arena.print("http={s}:{s}", .{ host, port }) });
    const ziex_version = env.get("ZIEX_VERSION");
    // "Listening on" goes to the null device below, as `zx` has its own banner.
    if (ziex_version != null) try argv.append(arena, "--control-fd=0");
    // For the config and `main`, which the app's build doesn't track.
    if (inner_port != null) try argv.append(arena, "--watch");

    // As wrangler does, from beside the config.
    const config_dir = std.Io.Dir.path.dirname(config) orelse ".";
    for ([_][]const u8{ ".env", ".env.local" }) |name| {
        const file = try std.Io.Dir.path.join(arena, &.{ config_dir, name });
        cwd.access(io, file, .{}) catch continue;
        try argv.appendSlice(arena, &.{ "--env-file", file });
    }

    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.next();
    while (args.next()) |arg| try argv.append(arena, arg);
    try argv.append(arena, config);

    const stop_on_eof = env.get("ZIEX_STOP_ON_EOF") != null;
    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = env,
        .stdin = if (stop_on_eof or ziex_version != null) .ignore else .inherit,
        .stderr = if (inner_port != null) .pipe else .inherit,
    }) catch |err| {
        std.log.err("failed to start {s}: {t}", .{ workerd, err });
        std.process.exit(1);
    };
    if (stop_on_eof) (try std.Thread.spawn(.{}, stopOnEof, .{ io, child.id.? })).detach();

    const outer_port = env.get("ZIEX_OUTER_PORT") orelse port;
    if (ziex_version) |v|
        std.debug.print("\x1b[1mZiex\x1b[0m \x1b[2m- v{s}\x1b[0m | http://localhost:{s} \x1b[2m(workerd v{s})\x1b[0m\n", .{ v, outer_port, options.version })
    else
        std.debug.print("\x1b[1mworkerd\x1b[0m \x1b[2m- v{s}\x1b[0m | http://localhost:{s}\n", .{ options.version, outer_port });

    if (child.stderr) |stderr| forwardStderr(io, stderr);

    std.process.exit(switch (try child.wait(io)) {
        .exited => |code| code,
        else => 1,
    });
}

// `--watch` also sees the app's own rebuilds, after which `zx dev` restarts workerd anyway.
const change_notice = "Noticed configuration change, reloading shortly...";

fn forwardStderr(io: std.Io, stderr: std.Io.File) void {
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = stderr.readStreaming(io, &.{&buf}) catch return;
        var rest: []const u8 = buf[0..n];
        while (std.mem.find(u8, rest, change_notice)) |i| {
            std.Io.File.stderr().writeStreamingAll(io, rest[0..i]) catch {};
            rest = rest[i + change_notice.len ..];
            if (std.mem.startsWith(u8, rest, "\r")) rest = rest[1..];
        }
        std.Io.File.stderr().writeStreamingAll(io, rest) catch {};
    }
}

fn stopOnEof(io: std.Io, id: Child.Id) void {
    var buf: [64]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &buf);
    _ = reader.interface.discardRemaining() catch {};
    if (comptime builtin.os.tag == .windows) {
        _ = std.os.windows.ntdll.NtTerminateProcess(id, @fromBackingInt(1));
    } else {
        _ = std.posix.system.kill(id, .TERM);
        // It drains first, and an open socket or event stream never ends.
        io.sleep(.fromMilliseconds(500), .awake) catch {};
        _ = std.posix.system.kill(id, .KILL);
    }
}
