const std = @import("std");
const builtin = @import("builtin");
const plugin_system = @import("plugin_system");
const Options = @import("util.zig").Options;

pub fn main(init: std.process.Init) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    var name: []const u8 = "npm";
    var node_arg: ?[]const u8 = null;
    var npm_cli_arg: ?[]const u8 = null;
    var package_json: ?[]const u8 = null;
    var dep_file_path: ?[]const u8 = null;

    var args = try init.minimal.args.iterateAllocator(arena);
    defer args.deinit();
    _ = args.next();

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--name")) {
            name = args.next() orelse return error.MissingName;
        } else if (std.mem.eql(u8, arg, "--node")) {
            node_arg = args.next() orelse return error.MissingNodePath;
        } else if (std.mem.eql(u8, arg, "--npm-cli")) {
            npm_cli_arg = args.next() orelse return error.MissingNpmCliPath;
        } else if (std.mem.eql(u8, arg, "--package-json")) {
            package_json = args.next() orelse return error.MissingPackageJson;
        } else if (std.mem.eql(u8, arg, "--dep-file")) {
            dep_file_path = args.next() orelse return error.MissingDepFilePath;
        }
    }

    const pkg_json = package_json orelse return error.MissingPackageJson;
    const project_dir = try cwd.realPathFileAlloc(io, std.fs.path.dirname(pkg_json) orelse ".", arena);

    var stdin_buffer: [4096]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &stdin_buffer);
    var stdin_writer = std.Io.Writer.Allocating.init(arena);
    _ = try stdin_reader.interface.streamRemaining(&stdin_writer.writer);
    const input_json = stdin_writer.written();
    const parsed = try std.json.parseFromSlice(Options, arena, if (input_json.len == 0) "{}" else input_json, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    const opts = parsed.value;

    // Absolute paths since the child runs in project_dir.
    const node = if (node_arg) |p| try cwd.realPathFileAlloc(io, p, arena) else "node";
    const npm_cli = if (npm_cli_arg) |p| try cwd.realPathFileAlloc(io, p, arena) else null;

    const has_lockfile = exists(io, project_dir, "package-lock.json") or exists(io, project_dir, "npm-shrinkwrap.json");
    const command: []const u8 = switch (opts.command) {
        // ci fails on a stale lockfile, so only use it in CI.
        .auto => if (has_lockfile and init.environ_map.get("CI") != null) "ci" else "install",
        .ci => "ci",
        .install => "install",
    };

    var argv: std.ArrayList([]const u8) = .empty;
    if (npm_cli) |cli| {
        try argv.appendSlice(arena, &.{ node, cli });
    } else {
        try argv.append(arena, if (builtin.os.tag == .windows) "npm.cmd" else "npm");
    }
    try argv.appendSlice(arena, &.{ command, "--no-audit", "--no-fund", "--loglevel=error" });
    for (opts.omit) |o| try argv.append(arena, try std.fmt.allocPrint(arena, "--omit={t}", .{o}));
    if (opts.ignore_scripts) try argv.append(arena, "--ignore-scripts");
    try argv.appendSlice(arena, opts.args);

    // Put the bundled node first on PATH so lifecycle scripts use it too.
    var env = try init.environ_map.clone(arena);
    if (node_arg != null) {
        const node_dir = std.fs.path.dirname(node) orelse ".";
        const path_key = if (builtin.os.tag == .windows) "Path" else "PATH";
        const new_path = if (env.get(path_key)) |old|
            try std.fmt.allocPrint(arena, "{s}{c}{s}", .{ node_dir, std.fs.path.delimiter, old })
        else
            node_dir;
        try env.put(path_key, new_path);
    }
    try env.put("npm_config_update_notifier", "false");

    var progress = std.Progress.start(io, .{ .root_name = "npm", .estimated_total_items = 1 });
    defer progress.end();
    const node_prog = progress.start(name, 0);
    defer {
        node_prog.end();
        progress.completeOne();
    }

    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .path = project_dir },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| {
        std.debug.print("npm [{s}] failed to spawn '{s}': {t}\n", .{ name, argv.items[0], err });
        return err;
    };
    const term = try child.wait(io);
    const ok = switch (term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) {
        std.debug.print("npm [{s}] {s} failed in {s}\n", .{ name, command, project_dir });
        std.process.exit(1);
    }

    if (dep_file_path) |dfp| {
        // Hashed after the run, so npm rewriting the lockfile doesn't force a rerun.
        var deps: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "package-lock.json", "npm-shrinkwrap.json", ".npmrc", "node_modules/.package-lock.json" }) |f| {
            if (exists(io, project_dir, f)) try deps.append(arena, try std.fs.path.join(arena, &.{ project_dir, f }));
        }
        try plugin_system.writeDepFile(arena, io, dfp, "node_modules", deps.items);
    }
}

fn exists(io: std.Io, dir_path: []const u8, sub_path: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}{c}{s}", .{ dir_path, std.fs.path.sep, sub_path }) catch return false;
    std.Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}
