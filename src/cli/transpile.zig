const std = @import("std");
const lang = @import("lang");
const app = @import("transpile/app.zig");
const client = @import("transpile/client.zig");
const cli_args = @import("root.zig");
const constant = @import("shared/constant.zig");
const Invocation = @import("shared/context.zig").Invocation;
const Manifest = @import("../build/Manifest.zig");
const Source = @import("transpile/Source.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const command = cli_args.transpile;

// What to write, by path in the output directory. Null keeps the file that is there.
pub const Files = std.array_hash_map.String(?[]const u8);

const Options = struct {
    path: []const u8,
    outdir: []const u8,
    verbose: bool,
    map: Source.MapMode,
    dep_file: ?[]const u8,
    // Route files to start from. The build passes them.
    roots: ?[]const u8,
    manifest: ?[]const u8,
    build_injections: ?[]const u8,
    exe_path: ?[]const u8,
    client_dir: ?[]const u8,
    build_id: u32,
    hash_sources: bool,
    prune: bool,
};

pub fn run(ctx: Invocation, args: anytype) !void {
    const io = ctx.app.io;
    var arena_instance: std.heap.ArenaAllocator = .init(ctx.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const kind = if (Dir.cwd().statFile(io, args.path, .{})) |stat| stat.kind else |err| switch (err) {
        error.IsDir => .directory,
        else => {
            std.debug.print("Error: Could not access path '{s}': {t}\n", .{ args.path, err });
            return err;
        },
    };
    if (args.@"copy-only") return copy(arena, io, args.path, kind, args.outdir);
    if (kind != .directory and !Source.isMarkup(args.path)) {
        std.debug.print("Error: File must have .zx, .mdzx, or .md extension, got '{s}'\n", .{args.path});
        return error.InvalidFileExtension;
    }

    const map: Source.MapMode = if (std.mem.eql(u8, args.map, "inline"))
        .inlined
    else if (args.map.len == 0 or std.mem.eql(u8, args.map, "none"))
        .none
    else
        .{ .file = args.map };

    if (kind != .directory and std.mem.eql(u8, args.outdir, ".zx")) {
        const source: Source = try .load(ctx.allocator, arena, io, "", args.path, args.path, .{ .map = map });
        try ctx.writer.writeAll(source.zig);
        if (source.map) |text| try Dir.cwd().writeFile(io, .{ .sub_path = map.file, .data = text });
        return;
    }

    try transpile(ctx.allocator, arena, io, kind, .{
        .path = args.path,
        .outdir = args.outdir,
        .verbose = args.verbose,
        .map = map,
        .dep_file = nonEmpty(args.@"dep-file"),
        .roots = nonEmpty(args.roots),
        .manifest = nonEmpty(args.manifest),
        .build_injections = nonEmpty(args.@"build-injections"),
        .exe_path = nonEmpty(args.@"exe-path"),
        .client_dir = nonEmpty(args.@"client-dir"),
        .build_id = std.fmt.parseInt(u32, args.@"build-id", 16) catch 0,
        .hash_sources = args.@"hash-sources",
        .prune = args.prune,
    });
}

fn nonEmpty(arg: []const u8) ?[]const u8 {
    return if (arg.len > 0) arg else null;
}

fn copy(arena: Allocator, io: std.Io, path: []const u8, kind: std.Io.File.Kind, outdir: []const u8) !void {
    var files: Files = .empty;
    if (kind == .directory) {
        var dir = try Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            try files.put(arena, try arena.dupe(u8, entry.path), try dir.readFileAlloc(io, entry.path, arena, .unlimited));
        }
    } else {
        try files.put(arena, Dir.path.basename(path), try Dir.cwd().readFileAlloc(io, path, arena, .unlimited));
    }
    try sync(arena, io, outdir, files, .{});
}

// Nothing is written until every output is known, so a failure leaves the last good ones.
fn transpile(gpa: Allocator, arena: Allocator, io: std.Io, kind: std.Io.File.Kind, options: Options) !void {
    const is_app = kind == .directory;
    const root_path = if (is_app) options.path else Dir.path.dirname(options.path) orelse ".";
    const sources = try loadSources(gpa, arena, io, .{
        .dir = root_path,
        .paths = if (is_app) try findRoots(arena, io, options) else &.{Dir.path.basename(options.path)},
        .options = .{ .map = options.map },
    });

    var files: Files = .empty;
    var inputs: std.array_hash_map.String([]const u8) = .empty;
    for (sources) |source| {
        try files.put(arena, source.output, source.zig);
        try inputs.put(arena, source.path, source.contents);
        for (source.embeds) |embed| {
            // An embedded `.zig` may be imported too.
            if (!files.contains(embed.path)) try files.put(arena, embed.path, embed.contents);
            try inputs.put(arena, embed.path, embed.contents);
        }
        if (options.verbose) std.debug.print("Transpiled: {s} -> {s}\n", .{ source.label, source.output });
    }

    if (!is_app) try files.put(arena, client.filename, try client.render(arena, sources));
    const routes = try app.collectRoutes(arena, &files);
    if (routes) |list| {
        var modules: std.ArrayList(app.Module) = .empty;
        var components: std.ArrayList(app.Component) = .empty;
        const in_client = try clientSources(arena, sources);
        for (sources) |source| {
            if (!Source.isMarkup(source.path)) continue;
            try modules.append(arena, .{ .path = source.output, .client = source.components.len > 0, .in_client = in_client.contains(source.path) });
            for (source.components) |component| {
                const file = source.componentFile(component.name);
                try components.append(arena, .{
                    .id = component.id,
                    .name = component.name,
                    .path = source.output,
                    .route = try app.componentRoute(arena, source.label),
                    .module = if (file) |path| try Source.outputPath(arena, path) else source.output,
                    .decl = if (file == null) component.name else null,
                });
            }
        }
        std.mem.sort(app.Module, modules.items, {}, app.Module.lessThan);
        if (options.client_dir) |dir| try client.read(arena, io, dir, &modules, &components);

        try app.generate(arena, &files, .{
            .routes = list,
            .modules = modules.items,
            .components = components.items,
            .build_id = if (options.hash_sources) try hashInputs(arena, options.build_id, inputs) else options.build_id,
        });
    }

    if (options.manifest) |path| {
        const manifest = try renderManifest(arena, io, path, routes orelse &.{}, options);
        try sync(arena, io, Dir.path.dirname(path) orelse ".", try .init(arena, &.{Dir.path.basename(path)}, &.{manifest}), .{});
        if (options.roots != null) try files.put(arena, constant.manifest_filename, manifest);
    }
    if (options.dep_file) |path| try writeDepFile(io, path, root_path, inputs.keys());
    if (options.map == .file) if (sources[0].map) |text| {
        try Dir.cwd().writeFile(io, .{ .sub_path = options.map.file, .data = text });
    };
    try sync(arena, io, options.outdir, files, .{ .prune = options.prune });
}

// The sources with `@client` components and everything they import.
fn clientSources(arena: Allocator, sources: []const Source) !std.array_hash_map.String(void) {
    var by_path: std.StringHashMapUnmanaged(*const Source) = .empty;
    var reached: std.array_hash_map.String(void) = .empty;
    for (sources) |*source| {
        try by_path.put(arena, source.path, source);
        if (source.components.len > 0) try reached.put(arena, source.path, {});
    }
    var i: usize = 0;
    while (i < reached.count()) : (i += 1) {
        const source = by_path.get(reached.keys()[i]) orelse continue;
        for (source.imports) |import| try reached.put(arena, import.path, {});
    }
    return reached;
}

const Roots = struct {
    dir: []const u8,
    paths: []const []const u8,
    options: Source.Options,
};

// Loads the roots and everything they import, one wave of new imports at a time.
fn loadSources(gpa: Allocator, arena: Allocator, io: std.Io, roots: Roots) ![]const Source {
    const progress = std.Progress.start(io, .{ .root_name = "Transpile" });
    defer progress.end();

    const dir_label = try workingPath(arena, io, roots.dir);
    var sources: std.ArrayList(Source) = .empty;
    var paths: std.array_hash_map.String(void) = .empty;
    for (roots.paths) |path| try paths.put(arena, path, {});

    while (sources.items.len < paths.count()) {
        const wave = try arena.dupe([]const u8, paths.keys()[sources.items.len..]);
        const results = try arena.alloc(anyerror!Source, wave.len);
        const labels = try arena.alloc([]const u8, wave.len);
        for (labels, wave) |*label, path| label.* = try Dir.path.resolveAllocPosix(arena, &.{ dir_label, path });

        // Without threads, as in the browser, each runs right here.
        var group: std.Io.Group = .init;
        errdefer group.cancel(io);
        for (wave, labels, results) |path, label, *result| {
            group.async(io, loadSource, .{ gpa, arena, io, roots.dir, path, label, roots.options, progress, result });
        }
        try group.await(io);

        for (wave, labels, results) |path, label, result| {
            const source = result catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => broken: {
                    std.debug.print("Error transpiling {s}: {t}\n", .{ label, err });
                    break :broken try Source.broken(arena, path, label, err);
                },
            };
            try sources.append(arena, source);
            for (source.imports) |import| try paths.put(arena, import.path, {});
        }
    }
    return sources.items;
}

fn loadSource(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    path: []const u8,
    label: []const u8,
    options: Source.Options,
    progress: std.Progress.Node,
    result: *anyerror!Source,
) void {
    result.* = Source.load(gpa, arena, io, root, path, label, options);
    progress.completeOne();
}

// The route files, or all markup in a directory without routes.
fn findRoots(arena: Allocator, io: std.Io, options: Options) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    if (options.roots) |list| {
        var lines = std.mem.tokenizeAny(u8, try Dir.cwd().readFileAlloc(io, list, arena, .unlimited), "\r\n");
        while (lines.next()) |line| try addRoot(arena, io, &paths, options.path, line);
        return paths.items;
    }

    var has_routes = false;
    for (constant.route_dirnames) |dirname| {
        walkRoots(arena, io, &paths, options, dirname, constant.isRouteRoot) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        has_routes = true;
    }
    if (!has_routes) try walkRoots(arena, io, &paths, options, "", Source.isMarkup);
    std.mem.sort([]const u8, paths.items, {}, app.lessThan);
    return paths.items;
}

fn walkRoots(
    arena: Allocator,
    io: std.Io,
    paths: *std.ArrayList([]const u8),
    options: Options,
    dirname: []const u8,
    isRoot: *const fn ([]const u8) bool,
) !void {
    const dir_path = try Dir.path.join(arena, &.{ options.path, dirname });
    const outdir = try workingPath(arena, io, options.outdir);
    var dir = try Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => {
            const path = try workingPath(arena, io, try Dir.path.join(arena, &.{ dir_path, entry.path }));
            if (!std.mem.eql(u8, path, outdir)) try walker.enter(io, entry);
        },
        .file, .sym_link => if (isRoot(entry.basename)) {
            try addRoot(arena, io, paths, options.path, try Dir.path.join(arena, &.{ dirname, entry.path }));
        },
        else => {},
    };
}

fn addRoot(arena: Allocator, io: std.Io, paths: *std.ArrayList([]const u8), root: []const u8, native_path: []const u8) !void {
    const path = try arena.dupe(u8, native_path);
    std.mem.replaceScalar(u8, path, '\\', '/');
    try paths.append(arena, try Source.find(arena, io, root, path) orelse return);
}

// `path` from the working directory, '/'-separated.
fn workingPath(arena: Allocator, io: std.Io, path: []const u8) ![]const u8 {
    const resolved = try Dir.path.resolveAlloc(arena, &.{path});
    if (std.mem.eql(u8, resolved, ".")) return "";
    // On WASI the working directory has no name to make other paths relative to.
    const relative = if (Dir.path.isAbsolute(resolved) or std.mem.startsWith(u8, resolved, ".."))
        try Dir.path.relativeAlloc(arena, try std.process.currentPathAlloc(io, arena), null, ".", resolved)
    else
        resolved;
    std.mem.replaceScalar(u8, relative, '\\', '/');
    return relative;
}

// Any edit changes the id, while the same sources give the same id on any machine.
fn hashInputs(arena: Allocator, seed: u32, inputs: std.array_hash_map.String([]const u8)) !u32 {
    const paths = try arena.dupe([]const u8, inputs.keys());
    std.mem.sort([]const u8, paths, {}, app.lessThan);

    var hash: std.hash.Fnv1a_32 = .init();
    hash.update(&std.mem.toBytes(seed));
    for (paths) |path| {
        const contents = inputs.get(path).?;
        hash.update(path);
        hash.update(contents);
    }
    return hash.final();
}

fn renderManifest(
    arena: Allocator,
    io: std.Io,
    path: []const u8,
    routes: []const Manifest.RouteEntry,
    options: Options,
) ![]const u8 {
    var manifest: Manifest = try .init(io, arena, path);
    if (options.build_injections) |injections_path| {
        const source = try Dir.cwd().readFileAllocOptions(io, injections_path, arena, .unlimited, .of(u8), 0);
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        if (source.len > 0) try manifest.mergeBuildInjections(try std.zon.parse.fromSlice([]const Manifest.AddElementOptions, .{
            .gpa = arena,
            .arena = arena,
            .source = source,
            .diagnostics = &diagnostics,
        }));
    }
    if (options.exe_path) |exe_path| manifest.exe_path = exe_path;
    manifest.transpile_dir = options.outdir;
    manifest.routes = routes;
    return manifest.render(arena);
}

pub fn writeDepFile(io: std.Io, path: []const u8, root_path: []const u8, inputs: []const []const u8) !void {
    var file = try Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    const w = &file_writer.interface;

    try w.print("{s}:", .{path});
    for (inputs) |input| {
        var path_buffer: [Dir.max_path_bytes]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&path_buffer);
        try w.writeByte(' ');
        for (try Dir.path.resolveAlloc(fixed.allocator(), &.{ root_path, input })) |c| {
            if (c == ' ') try w.writeByte('\\');
            try w.writeByte(c);
        }
    }
    try w.writeByte('\n');
    try w.flush();
}

const SyncOptions = struct {
    prune: bool = false,
};

// Makes the output directory hold `files`. Unchanged ones aren't touched: that would start
// another build under `zig build --watch`.
fn sync(arena: Allocator, io: std.Io, outdir: []const u8, files: Files, options: SyncOptions) !void {
    const cwd: Dir = .cwd();
    try cwd.createDirPath(io, outdir);
    for (files.keys(), files.values()) |file, contents| {
        const new = contents orelse continue;
        const path = try Dir.path.join(arena, &.{ outdir, file });
        const old: ?[]const u8 = cwd.readFileAlloc(io, path, arena, .limited(new.len + 1)) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => null,
        };
        if (old) |bytes| if (std.mem.eql(u8, bytes, new)) continue;
        try writeOutput(io, path, new);
    }
    if (options.prune) try pruneDir(arena, io, outdir, files);
}

// Another build of the app may be pruning the same directory, which Windows reports as any
// of several errors, so these try a few times.
const max_attempts = 20;
const retry_delay: std.Io.Duration = .fromMilliseconds(10);

fn writeOutput(io: std.Io, path: []const u8, data: []const u8) !void {
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        const err = if (tryWrite(io, path, data)) |_| return else |err| err;
        switch (err) {
            error.FileNotFound, error.AccessDenied, error.FileBusy, error.Unexpected => {},
            else => return err,
        }
        if (attempt == max_attempts) return err;
        try io.sleep(retry_delay, .awake);
    }
}

fn tryWrite(io: std.Io, path: []const u8, data: []const u8) !void {
    const cwd: Dir = .cwd();
    try cwd.createDirPath(io, Dir.path.dirname(path).?);
    try cwd.writeFile(io, .{ .sub_path = path, .data = data });
}

fn deleteOutput(io: std.Io, dir: Dir, path: []const u8, kind: enum { file, directory }) !void {
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        const result: anyerror!void = switch (kind) {
            .file => dir.deleteFile(io, path),
            .directory => dir.deleteDir(io, path),
        };
        const err = if (result) |_| return else |err| err;
        switch (err) {
            error.FileNotFound, error.DirNotEmpty => return,
            error.AccessDenied, error.FileBusy, error.Unexpected => {},
            else => return err,
        }
        if (attempt == max_attempts) return err;
        try io.sleep(retry_delay, .awake);
    }
}

// Deletes what isn't in `files`.
fn pruneDir(arena: Allocator, io: std.Io, outdir: []const u8, files: Files) !void {
    var dir = try Dir.cwd().openDir(io, outdir, .{ .iterate = true });
    defer dir.close(io);

    var stale: std.ArrayList([]const u8) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (true) {
        const next = walker.next(io) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        const entry = next orelse break;
        const path = try arena.dupe(u8, entry.path);
        if (entry.kind == .directory) {
            try dirs.append(arena, path);
            continue;
        }
        const key = try arena.dupe(u8, path);
        std.mem.replaceScalar(u8, key, '\\', '/');
        if (!files.contains(key)) try stale.append(arena, path);
    }
    for (stale.items) |path| try deleteOutput(io, dir, path, .file);
    // Parents come first in the walk.
    while (dirs.pop()) |path| try deleteOutput(io, dir, path, .directory);
}
