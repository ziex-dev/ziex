const std = @import("std");
const builtin = @import("builtin");
const plugin_system = @import("plugin_system");
const Options = @import("util.zig").Options;
const estimate = @import("estimate.zig");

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
    // silly logs one line per package, parsed below for progress.
    try argv.appendSlice(arena, &.{ command, "--no-audit", "--no-fund", "--loglevel=silly" });
    for (opts.omit) |o| try argv.append(arena, try arena.print("--omit={t}", .{o}));
    if (opts.ignore_scripts) try argv.append(arena, "--ignore-scripts");
    try argv.appendSlice(arena, opts.args);

    // Put the bundled node first on PATH so lifecycle scripts use it too.
    var env = try init.environ_map.clone(arena);
    if (node_arg != null) {
        const node_dir = std.fs.path.dirname(node) orelse ".";
        const path_key = if (builtin.os.tag == .windows) "Path" else "PATH";
        const new_path = if (env.get(path_key)) |old|
            try arena.print("{s}{c}{s}", .{ node_dir, std.fs.path.delimiter, old })
        else
            node_dir;
        try env.put(path_key, new_path);
    }
    try env.put("npm_config_update_notifier", "false");

    // Root node replaces the step's node in `zig build`: "[n/total] <name>" > current package.
    const is_ci = std.mem.eql(u8, command, "ci");
    const total = estimate.tarballCount(arena, io, project_dir, opts.omit, !is_ci);
    const root_name = if (std.mem.eql(u8, name, "npm"))
        try arena.print("npm {s}", .{command})
    else
        try arena.print("npm {s} ({s})", .{ command, name });
    const node_prog = std.Progress.start(io, .{ .root_name = root_name, .estimated_total_items = total });
    defer node_prog.end();

    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .path = project_dir },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .pipe,
    }) catch |err| {
        std.debug.print("npm [{s}] failed to spawn '{s}': {t}\n", .{ name, argv.items[0], err });
        return err;
    };
    try reportProgress(arena, io, child.stderr.?, node_prog, total);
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

/// Maps npm's silly log to progress; forwards errors and non-log output to stderr.
/// Counts tarball fetches: `ADD` lines are only logged in a burst after reify.
fn reportProgress(arena: std.mem.Allocator, io: std.Io, stderr: std.Io.File, node: std.Progress.Node, total: usize) !void {
    // A cold cache logs a `cache` lookup and a `fetch` for the same tarball; count each url once.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var buf: [64 * 1024]u8 = undefined;
    var reader = stderr.readerStreaming(io, &buf);
    const r = &reader.interface;
    const activity = node.start("resolving", 0);
    defer activity.end();

    while (true) {
        const line = r.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                _ = r.discardDelimiterInclusive('\n') catch break;
                continue;
            },
            else => |e| return e,
        } orelse break;

        if (after(line, "npm http ")) |rest| {
            if (tarballUrl(rest)) |url| {
                const entry = try seen.getOrPut(arena, url);
                if (entry.found_existing) continue;
                entry.key_ptr.* = try arena.dupe(u8, url);
                // Keep a stale lockfile estimate from showing e.g. 3/1.
                if (total != 0 and seen.count() > total) node.setEstimatedTotalItems(seen.count());
                node.completeOne();
                const pkg = tarballName(rest, url);
                activity.setName(pkg);
            }
        } else if (after(line, "npm info run ")) |rest| {
            // "<pkg>@<ver> <event> ..." -> "<pkg>@<ver> <event>"
            var it = std.mem.tokenizeScalar(u8, rest, ' ');
            _ = it.next();
            _ = it.next();
            activity.setName(rest[0..it.index]);
        } else if (std.mem.startsWith(u8, line, "npm silly reify")) {
            activity.setName("fetching");
        } else if (std.mem.startsWith(u8, line, "npm error") or !std.mem.startsWith(u8, line, "npm ")) {
            std.debug.print("{s}\n", .{line});
        }
    }
}

fn tarballUrl(rest: []const u8) ?[]const u8 {
    const url_start = std.mem.find(u8, rest, "https://") orelse std.mem.find(u8, rest, "http://") orelse return null;
    const url_end = std.mem.findScalarPos(u8, rest, url_start, ' ') orelse rest.len;
    const url = rest[url_start..url_end];
    return if (std.mem.endsWith(u8, url, ".tgz")) url else null;
}

/// "cache foo@https://.../foo-1.0.0.tgz 0ms" -> "foo"; "fetch GET 200 https://.../foo-1.0.0.tgz" -> "foo-1.0.0".
fn tarballName(rest: []const u8, url: []const u8) []const u8 {
    const url_start = @intFromPtr(url.ptr) - @intFromPtr(rest.ptr);
    const head = rest[0..url_start];
    if (std.mem.endsWith(u8, head, "@")) {
        const name_start = if (std.mem.findScalarLast(u8, head, ' ')) |i| i + 1 else 0;
        if (name_start < head.len - 1) return head[name_start .. head.len - 1];
    }
    const base = url[(std.mem.findScalarLast(u8, url, '/') orelse 0) + 1 ..];
    return base[0 .. base.len - ".tgz".len];
}

fn after(line: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    return line[prefix.len..];
}

fn exists(io: std.Io, dir_path: []const u8, sub_path: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}{c}{s}", .{ dir_path, std.fs.path.sep, sub_path }) catch return false;
    std.Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}
