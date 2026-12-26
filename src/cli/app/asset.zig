const std = @import("std");
const dwarf = @import("lang").dwarf;

const context = @import("../shared/context.zig");
const Manifest = @import("../../build/Manifest.zig");
const hashing = @import("../../build/init/hashing.zig");
const AddElementOptions = @import("../../Build.zig").AddElementOptions;
const cli_args = @import("../root.zig");
const webglue = @import("../../build/webglue.zig");
const transpile = @import("../transpile.zig");

const Invocation = context.Invocation;
const log = std.log.scoped(.cli);
pub const command = cli_args.@"app.asset";

pub fn run(ctx: Invocation, args: anytype) !void {
    const app = ctx.app;
    const io = app.io;

    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const src_path = args.src;
    const dest_dir = nonEmpty(args.outdir) orelse {
        try ctx.writer.print("Missing --outdir\n", .{});
        return error.MissingOutdir;
    };

    const file_stem = args.@"file-stem";
    const file_ext = args.ext;
    const clean_dest = args.clean;
    const no_hash = !args.hash;

    const manifest_in = nonEmpty(args.manifest);
    const manifest_out = nonEmpty(args.@"manifest-out");
    if ((manifest_in == null) != (manifest_out == null)) {
        try ctx.writer.print("--manifest and --manifest-out must be used together\n", .{});
        return error.MissingManifestPair;
    }
    const href_stem = nonEmpty(args.@"href-stem");
    if (manifest_in != null and href_stem == null) {
        try ctx.writer.print("Missing --href-stem (required when updating a manifest)\n", .{});
        return error.MissingHrefStem;
    }

    // `.js` + `--wasm`: prepend the `__zx_web` shims the wasm imports, in a block so they stay off `window`.
    const content: ?[]const u8 = if (nonEmpty(args.wasm)) |wasm_path| blk: {
        const wasm = try std.Io.Dir.cwd().readFileAlloc(io, wasm_path, allocator, .unlimited);
        const glue = try webglue.generate(allocator, wasm);
        const js = try std.Io.Dir.cwd().readFileAlloc(io, src_path, allocator, .unlimited);
        break :blk try std.mem.concat(allocator, u8, &.{ "{const __zx_web=", glue, ";\n", js, "\n}\n" });
    } else if (args.@"map-debug") try mapDebugInfo(allocator, io, src_path, .{
        .generated = nonEmpty(args.@"generated-dir"),
        .source = nonEmpty(args.@"source-dir"),
    }, nonEmpty(args.@"dep-file")) else null;

    const dest_name, const href = if (no_hash) blk: {
        const name = try allocator.print("{s}{s}", .{ file_stem, file_ext });
        const url = if (href_stem) |stem|
            try allocator.print("{s}{s}", .{ stem, file_ext })
        else
            "";
        break :blk .{ name, url };
    } else blk: {
        const bytes = content orelse try std.Io.Dir.cwd().readFileAlloc(io, src_path, allocator, .unlimited);
        const hash_input = if (std.mem.eql(u8, file_ext, ".wasm"))
            try hashing.hashInput(allocator, bytes)
        else
            bytes;

        const hash_tag = hashing.contentTag(hash_input);
        const name = try allocator.print("{s}.{s}{s}", .{ file_stem, &hash_tag, file_ext });
        const url = if (href_stem) |stem|
            try allocator.print("{s}.{s}{s}", .{ stem, &hash_tag, file_ext })
        else
            "";
        break :blk .{ name, url };
    };

    if (std.Io.Dir.path.dirname(dest_dir)) |parent| {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }

    if (clean_dest) {
        std.Io.Dir.cwd().deleteTree(io, dest_dir) catch {};
    }
    try std.Io.Dir.cwd().createDirPath(io, dest_dir);

    const dest_path = try std.Io.Dir.path.join(allocator, &.{ dest_dir, dest_name });
    if (content) |bytes| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest_path, .data = bytes });
    } else {
        try std.Io.Dir.cwd().copyFile(src_path, std.Io.Dir.cwd(), dest_path, io, .{ .make_path = true });
    }

    // A client wasm also gets `<name>.web.js` beside it: its `__zx_web` shims,
    // loaded by init() when the bindings script didn't have them prepended.
    if (std.mem.eql(u8, file_ext, ".wasm")) {
        const wasm = content orelse try std.Io.Dir.cwd().readFileAlloc(io, src_path, allocator, .unlimited);
        const glue = try webglue.generate(allocator, wasm);
        const stem = dest_name[0 .. dest_name.len - file_ext.len];
        const glue_path = try std.Io.Dir.path.join(allocator, &.{ dest_dir, try allocator.print("{s}.web.js", .{stem}) });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = glue_path, .data = try allocator.print("export default {s};\n", .{glue}) });
    }

    if (nonEmpty(args.@"href-out")) |out| {
        if (href_stem == null) return error.MissingHrefStem;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = href });
    }

    if (manifest_in) |min| {
        var manifest = try Manifest.init(io, allocator, min);

        const kind = std.meta.stringToEnum(AddElementOptions.Id, args.kind) orelse {
            try ctx.writer.print("Unknown --kind '{s}'\n", .{args.kind});
            return error.UnknownInjectionKind;
        };
        try manifest.upsertInjection(try AddElementOptions.managed(allocator, kind, href));

        try manifest.commitTo(io, manifest_out.?);
    }
}

const AppDirs = struct { generated: ?[]const u8, source: ?[]const u8 };

// The wasm at `path`, with the original sources in place of their transpiled copies.
fn mapDebugInfo(arena: std.mem.Allocator, io: std.Io, path: []const u8, dirs: AppDirs, dep_file: ?[]const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const wasm = try cwd.readFileAlloc(io, path, arena, .unlimited);
    var sources: dwarf.Sources = .empty;
    const mapped = remapWasm(arena, io, wasm, dirs, &sources) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => blk: {
            log.warn("unable to map the debug info of {s} to its sources: {t}", .{ path, err });
            break :blk wasm;
        },
    };
    // A map can change without the wasm.
    if (dep_file) |out| try transpile.writeDepFile(io, out, "", sources.keys());
    return mapped;
}

fn remapWasm(arena: std.mem.Allocator, io: std.Io, wasm: []const u8, dirs: AppDirs, sources: *dwarf.Sources) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    for (try dwarf.filePaths(arena, wasm)) |generated| {
        const zig = cwd.readFileAlloc(io, generated, arena, .unlimited) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => continue,
        };
        // The marker of a map can also be in ordinary code.
        const mapped = dwarf.Source.parse(arena, zig) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => null,
        };
        var source = mapped orelse dwarf.Source{ .path = try originalPath(arena, dirs, generated) orelse continue };
        source.path = cwd.realPathFileAlloc(io, source.path, arena) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => continue,
        };
        try sources.put(arena, generated, source);
    }
    return dwarf.remap(arena, wasm, sources);
}

// Where a `.zig` the transpiler copied is from.
fn originalPath(arena: std.mem.Allocator, dirs: AppDirs, copy: []const u8) !?[]const u8 {
    const Path = std.Io.Dir.path;
    const generated = try Path.resolveAlloc(arena, &.{dirs.generated orelse return null});
    const rest = std.mem.cutPrefix(u8, copy, generated) orelse return null;
    if (rest.len == 0 or !Path.isSep(rest[0])) return null;
    return try Path.join(arena, &.{ dirs.source orelse return null, rest[1..] });
}

fn nonEmpty(value: []const u8) ?[]const u8 {
    return if (value.len == 0) null else value;
}
