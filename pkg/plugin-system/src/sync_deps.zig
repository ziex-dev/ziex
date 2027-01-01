// sync-deps <zig> <build.zig.zon> <tmp dir>: sets the dependencies given as JSON on stdin, with their hashes.
//
// `zig fetch --save` hashes a whole package, whatever its `paths`. So Zig is asked to build a
// project that has the dependencies without a hash, and its errors tell what they should be.
const std = @import("std");
const Ast = std.zig.Ast;

pub const Dep = struct {
    name: []const u8,
    url: []const u8,
    version: []const u8,
    // Everything if empty.
    paths: []const []const u8 = &.{},
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.Usage;
    const zig, const zon_path, const tmp_path = .{ args[1], args[2], args[3] };
    const cwd = std.Io.Dir.cwd();

    var buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &buf);
    const deps = try std.json.parseFromSliceLeaky([]const Dep, arena, try stdin.interface.allocRemaining(arena, .unlimited), .{});

    const hashes = try fetchHashes(arena, io, init.environ_map, zig, try cwd.openDir(io, tmp_path, .{}), tmp_path, deps);
    const source = try cwd.readFileAllocOptions(io, zon_path, arena, .unlimited, .of(u8), 0);
    try cwd.writeFile(io, .{ .sub_path = zon_path, .data = try update(arena, source, deps, hashes) });
}

fn fetchHashes(arena: std.mem.Allocator, io: std.Io, parent_env: *const std.process.Environ.Map, zig: []const u8, tmp: std.Io.Dir, tmp_path: []const u8, deps: []const Dep) ![]const []const u8 {
    var zon: std.Io.Writer.Allocating = .init(arena);
    try zon.writer.writeAll(".{ .name = .sync_deps, .version = \"0.0.0\", .fingerprint = 0x6ff943bc67c95acd, .paths = .{\"\"}, .dependencies = .{\n");
    for (deps) |dep| try writeDep(&zon.writer, dep, null);
    try zon.writer.writeAll("} }\n");
    try tmp.writeFile(io, .{ .sub_path = "build.zig.zon", .data = zon.written() });
    try tmp.writeFile(io, .{ .sub_path = "build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" });

    // The packages of every platform are big: unpack them where they can be deleted.
    var env = try parent_env.clone(arena);
    _ = env.swapRemove("ZIG_LOCAL_PKG_DIR");
    defer tmp.deleteTree(io, "zig-pkg") catch {};
    const result = try std.process.run(arena, io, .{ .argv = &.{ zig, "build" }, .cwd = .{ .path = tmp_path }, .environ_map = &env });

    const hashes = try arena.alloc([]const u8, deps.len);
    for (deps, hashes) |dep, *hash| {
        const start = try arena.print("expected .hash = \"{s}-{s}-", .{ dep.name, dep.version });
        const i = std.mem.find(u8, result.stderr, start) orelse std.process.fatal("no hash for {s}:\n{s}", .{ dep.name, result.stderr });
        const rest = result.stderr[i + "expected .hash = \"".len ..];
        hash.* = rest[0..std.mem.findScalar(u8, rest, '"').?];
    }
    return hashes;
}

fn writeDep(w: *std.Io.Writer, dep: Dep, hash: ?[]const u8) !void {
    try w.print(".{f} = .{{\n.url = \"{f}\",\n", .{ std.zig.fmtId(dep.name), std.zig.fmtString(dep.url) });
    if (hash) |h| try w.print(".hash = \"{f}\",\n", .{std.zig.fmtString(h)});
    try w.print(".version = \"{f}\",\n", .{std.zig.fmtString(dep.version)});
    if (dep.paths.len > 0) {
        try w.writeAll(".paths = .{");
        for (dep.paths, 0..) |path, i| try w.print("{s}\"{f}\"", .{ if (i == 0) " " else ", ", std.zig.fmtString(path) });
        try w.writeAll(" },\n");
    }
    try w.writeAll(".lazy = true,\n},\n");
}

// `source` with `deps` replaced where they are, and the new ones at the end.
fn update(arena: std.mem.Allocator, source: [:0]const u8, deps: []const Dep, hashes: []const []const u8) ![]const u8 {
    const ast = try Ast.parse(arena, source, .{ .mode = .zon });
    if (ast.errors.len > 0) return error.InvalidManifest;
    var buf: [2]Ast.Node.Index = undefined;
    const root = ast.fullStructInit(&buf, ast.nodeData(.root).node) orelse return error.InvalidManifest;
    const list = for (root.ast.fields) |field| {
        if (std.mem.eql(u8, fieldName(ast, field), "dependencies")) break field;
    } else return error.NoDependencies;

    var out: std.Io.Writer.Allocating = .init(arena);
    const done = try arena.alloc(bool, deps.len);
    @memset(done, false);
    var end: usize = 0;
    var list_buf: [2]Ast.Node.Index = undefined;
    if (ast.fullStructInit(&list_buf, list)) |fields| for (fields.ast.fields) |field| {
        const i = for (deps, 0..) |dep, i| {
            if (std.mem.eql(u8, fieldName(ast, field), dep.name)) break i;
        } else continue;
        try out.writer.writeAll(source[end..ast.tokenStart(ast.firstToken(field) - 3)]);
        try writeDep(&out.writer, deps[i], hashes[i]);
        done[i] = true;
        end = ast.tokenStart(ast.lastToken(field)) + 1;
        if (source[end] == ',') end += 1;
        if (source[end] == '\n') end += 1;
    };
    const close = ast.tokenStart(ast.lastToken(list));
    try out.writer.writeAll(source[end..close]);
    for (deps, hashes, done) |dep, hash, d| if (!d) try writeDep(&out.writer, dep, hash);
    try out.writer.writeAll(source[close..]);

    const formatted = try Ast.parse(arena, try arena.dupeSentinel(u8, out.written(), 0), .{ .mode = .zon });
    if (formatted.errors.len > 0) return error.InvalidManifest;
    return formatted.renderAlloc(arena);
}

fn fieldName(ast: Ast, field: Ast.Node.Index) []const u8 {
    const name = ast.tokenSlice(ast.firstToken(field) - 2);
    return if (std.mem.startsWith(u8, name, "@\"")) name[2 .. name.len - 1] else name;
}

test update {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const source =
        \\.{
        \\    .dependencies = .{
        \\        .local = .{ .path = "../local" },
        \\        // Kept.
        \\        .old = .{
        \\            .url = "https://example.com/old-1.tgz",
        \\            .hash = "N-V-1",
        \\            .lazy = true,
        \\        },
        \\    },
        \\    .paths = .{""},
        \\}
        \\
    ;
    try std.testing.expectEqualStrings(
        \\.{
        \\    .dependencies = .{
        \\        .local = .{ .path = "../local" },
        \\        // Kept.
        \\        .old = .{
        \\            .url = "https://example.com/old-2.tgz",
        \\            .hash = "old-2.0.0-x",
        \\            .version = "2.0.0",
        \\            .paths = .{ "bin", "LICENSE" },
        \\            .lazy = true,
        \\        },
        \\        .new = .{
        \\            .url = "https://example.com/new.tgz",
        \\            .hash = "new-1.0.0-y",
        \\            .version = "1.0.0",
        \\            .lazy = true,
        \\        },
        \\    },
        \\    .paths = .{""},
        \\}
        \\
    , try update(arena_state.allocator(), source, &.{
        .{ .name = "new", .url = "https://example.com/new.tgz", .version = "1.0.0" },
        .{ .name = "old", .url = "https://example.com/old-2.tgz", .version = "2.0.0", .paths = &.{ "bin", "LICENSE" } },
    }, &.{ "new-1.0.0-y", "old-2.0.0-x" }));
}
