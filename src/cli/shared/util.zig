fn resolveBinPath(io: std.Io, allocator: std.mem.Allocator, binpath: []const u8) ![]const u8 {
    if (fileExists(io, binpath)) {
        return allocator.dupe(u8, binpath);
    }

    if (builtin.os.tag == .windows and !std.mem.endsWith(u8, binpath, ".exe")) {
        const exe_binpath = try allocator.print("{s}.exe", .{binpath});
        if (fileExists(io, exe_binpath)) {
            return exe_binpath;
        }
        allocator.free(exe_binpath);
    }

    return allocator.dupe(u8, binpath);
}

fn fileExists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// Resolve the zig executable for nested `zig build` / `zig fetch` calls.
///
/// Preference order:
/// 1. Explicit `--zig-path` (anything other than the default `"zig"`)
/// 2. `ZIEX_ZIG_PATH` (absolute path injected by `zig build zx`)
/// 3. `_` when it names a `zig` binary
/// 4. The original `zig_path` (usually `"zig"`, resolved via PATH)
pub fn resolveZigExe(environ_map: ?*const std.process.Environ.Map, zig_path: []const u8) []const u8 {
    if (zig_path.len > 0 and !std.mem.eql(u8, zig_path, "zig")) return zig_path;

    if (environ_map) |m| {
        if (m.get("ZIEX_ZIG_PATH")) |p| {
            if (p.len > 0) return p;
        }
        if (m.get("_")) |p| {
            const base = std.Io.Dir.path.basename(p);
            if (std.mem.eql(u8, base, "zig") or std.mem.eql(u8, base, "zig.exe")) return p;
        }
    }

    return if (zig_path.len > 0) zig_path else "zig";
}

pub fn spawnZig(io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    var argv_buf: [64][]const u8 = undefined;
    var spawn_opts = options;

    if (options.argv.len > 0 and options.argv.len <= argv_buf.len) {
        const resolved = resolveZigExe(options.environ_map, options.argv[0]);
        if (!std.mem.eql(u8, resolved, options.argv[0])) {
            log.debug("resolved zig exe {s} -> {s}", .{ options.argv[0], resolved });
            copyArgv(&argv_buf, options.argv);
            argv_buf[0] = resolved;
            spawn_opts.argv = argv_buf[0..options.argv.len];
        }
    }

    return std.process.spawn(io, spawn_opts) catch |err| switch (err) {
        error.FileNotFound => {
            if (spawn_opts.argv.len == 0 or spawn_opts.argv.len > argv_buf.len) return err;

            log.debug("zig not found at {s}, resolving from PATH", .{spawn_opts.argv[0]});
            return trySpawnZigFromPath(io, spawn_opts, &argv_buf) catch |path_err| switch (path_err) {
                error.FileNotFound => trySpawnZigFromUnderscore(io, spawn_opts, &argv_buf),
                else => return path_err,
            };
        },
        else => return err,
    };
}

fn trySpawnZigFromPath(
    io: std.Io,
    options: std.process.SpawnOptions,
    argv_buf: *[64][]const u8,
) std.process.SpawnError!std.process.Child {
    const environ_map = options.environ_map orelse return error.FileNotFound;
    const path = environ_map.get("PATH") orelse return error.FileNotFound;
    const delimiter: u8 = if (builtin.os.tag == .windows) ';' else ':';
    const exe_name = if (builtin.os.tag == .windows) "zig.exe" else "zig";
    var entries = std.mem.splitScalar(u8, path, delimiter);
    var candidate_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

    while (entries.next()) |entry| {
        if (entry.len == 0) continue;
        const separator = if (std.mem.endsWith(u8, entry, "/") or std.mem.endsWith(u8, entry, "\\")) "" else std.Io.Dir.path.sep_str;
        const candidate = std.mem.print(&candidate_buf, "{s}{s}{s}", .{ entry, separator, exe_name }) catch continue;

        copyArgv(argv_buf, options.argv);
        argv_buf[0] = candidate;
        var retry = options;
        retry.argv = argv_buf[0..options.argv.len];
        return std.process.spawn(io, retry) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }

    return error.FileNotFound;
}

fn trySpawnZigFromUnderscore(
    io: std.Io,
    options: std.process.SpawnOptions,
    argv_buf: *[64][]const u8,
) std.process.SpawnError!std.process.Child {
    const environ_map = options.environ_map orelse return error.FileNotFound;
    const underscore = environ_map.get("_") orelse return error.FileNotFound;
    const base = std.Io.Dir.path.basename(underscore);
    if (!std.mem.eql(u8, base, "zig") and !std.mem.eql(u8, base, "zig.exe")) return error.FileNotFound;
    if (std.mem.eql(u8, options.argv[0], underscore)) return error.FileNotFound;

    log.debug("zig not on PATH, falling back to _={s}", .{underscore});
    copyArgv(argv_buf, options.argv);
    argv_buf[0] = underscore;
    var retry = options;
    retry.argv = argv_buf[0..options.argv.len];
    return std.process.spawn(io, retry);
}

pub fn exitZigSpawnFailed(zig_path: []const u8, err: anyerror) noreturn {
    switch (err) {
        error.FileNotFound => {
            if (zig_path.len == 0 or std.mem.eql(u8, zig_path, "zig")) {
                std.log.err("zig not found in PATH", .{});
            } else {
                std.log.err("zig not found at '{s}'", .{zig_path});
            }
            std.debug.print(
                \\
                \\  Ziex needs Zig to build your app. Install it from https://ziglang.org/download/
                \\  and make sure it is in PATH, or pass --zig-path <path>.
                \\
                \\
            , .{});
        },
        error.AccessDenied, error.PermissionDenied => std.log.err("zig at '{s}' is not executable ({s})", .{ zig_path, @errorName(err) }),
        else => std.log.err("failed to start zig ({s})", .{@errorName(err)}),
    }
    std.process.exit(1);
}

/// Appends `defines` (`-D` options) then `build_args`; a `-D` in `build_args` drops `defines` of the same name.
pub fn appendBuildArgs(
    allocator: std.mem.Allocator,
    argv: *std.ArrayList([]const u8),
    defines: []const []const u8,
    build_args: []const u8,
) !void {
    for (defines) |define| {
        const name = defineName(define) orelse define;
        var it = std.mem.tokenizeScalar(u8, build_args, ' ');
        const overridden = while (it.next()) |arg| {
            const arg_name = defineName(arg) orelse continue;
            if (std.mem.eql(u8, arg_name, name)) break true;
        } else false;
        if (!overridden) try argv.append(allocator, define);
    }
    var it = std.mem.tokenizeScalar(u8, build_args, ' ');
    while (it.next()) |arg| try argv.append(allocator, arg);
}

fn defineName(arg: []const u8) ?[]const u8 {
    const opt = std.mem.cutPrefix(u8, arg, "-D") orelse return null;
    return opt[0 .. std.mem.indexOfScalar(u8, opt, '=') orelse opt.len];
}

fn copyArgv(dst: *[64][]const u8, src: []const []const u8) void {
    for (src, 0..) |arg, index| dst[index] = arg;
}

const ManifestApp = @import("../../build/Manifest.zig").App;
const CliConstant = @import("constant.zig");

/// Resolve `manifest/app.zon` under install-prefix, or an explicit `--manifest` path.
pub fn resolveManifestPath(
    allocator: std.mem.Allocator,
    install_prefix: []const u8,
    manifest_override: []const u8,
) ![]const u8 {
    if (manifest_override.len > 0) return try allocator.dupe(u8, manifest_override);
    return try std.Io.Dir.path.join(allocator, &.{ install_prefix, CliConstant.default_manifest_relpath });
}

/// Read `transpile_dir` from an app manifest; empty when unknown (e.g. not built yet).
pub fn resolveTranspileDir(
    io: std.Io,
    allocator: std.mem.Allocator,
    manifest_path: []const u8,
) ![]const u8 {
    const source = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, .unlimited) catch {
        return try allocator.dupe(u8, "");
    };
    defer allocator.free(source);
    if (source.len == 0) return try allocator.dupe(u8, "");

    const source_z = try allocator.dupeSentinel(u8, source, 0);
    defer allocator.free(source_z);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const manifest = std.zon.parse.fromSlice(ManifestApp, .{
        .gpa = allocator,
        .arena = arena.allocator(),
        .source = source_z,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch {
        return try allocator.dupe(u8, "");
    };

    if (manifest.transpile_dir) |dir| {
        if (dir.len > 0) return try allocator.dupe(u8, dir);
    }
    return try allocator.dupe(u8, "");
}

/// Resolve the installed app executable from `manifest/app.zon`, or `--bin-path`.
pub fn resolveExePath(
    io: std.Io,
    allocator: std.mem.Allocator,
    install_prefix: []const u8,
    binpath_override: []const u8,
) ![]const u8 {
    if (binpath_override.len > 0) {
        _ = std.Io.Dir.cwd().statFile(io, binpath_override, .{}) catch return error.ExecutableNotFound;
        return try allocator.dupe(u8, binpath_override);
    }

    const manifest_path = try std.Io.Dir.path.join(allocator, &.{ install_prefix, CliConstant.default_manifest_relpath });
    defer allocator.free(manifest_path);

    const source = try std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, .unlimited);
    defer allocator.free(source);

    const source_z = try allocator.dupeSentinel(u8, source, 0);
    defer allocator.free(source_z);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const manifest = try std.zon.parse.fromSlice(ManifestApp, .{
        .gpa = allocator,
        .arena = arena.allocator(),
        .source = source_z,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    });

    const rel = manifest.exe_path orelse return error.ExecutableNotFound;
    const path = try std.Io.Dir.path.join(allocator, &.{ install_prefix, rel });
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return error.ExecutableNotFound;
    return path;
}

const ignore_dirs = [_][]const u8{".well-known" ++ std.Io.Dir.path.sep_str ++ "_zx"};
fn shouldIgnorePath(path: []const u8) bool {
    for (ignore_dirs) |ignore_dir| {
        if (std.mem.startsWith(u8, path, ignore_dir)) return true;
    }
    return false;
}
pub fn copydirs(
    io: std.Io,
    allocator: std.mem.Allocator,
    base_dir: []const u8,
    source_dirs: []const []const u8,
    dest_dir: []const u8,
    public_to_root: bool,
    printer: *tui.Printer,
) !void {
    for (source_dirs) |source_dir| {
        const source_path = try std.Io.Dir.path.join(allocator, &.{ base_dir, source_dir });
        defer allocator.free(source_path);

        var source = std.Io.Dir.cwd().openDir(io, source_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.NotDir => continue,
            else => return err,
        };
        defer source.close(io);

        std.Io.Dir.cwd().createDirPath(io, dest_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };

        var dest = try std.Io.Dir.cwd().openDir(io, dest_dir, .{});
        defer dest.close(io);

        var walker = try source.walk(allocator);
        defer walker.deinit(io);

        while (try walker.next(io)) |entry| {
            const src_path = try std.Io.Dir.path.join(allocator, &.{ source_path, entry.path });
            defer allocator.free(src_path);

            const rel_base = if ((public_to_root and std.mem.eql(u8, source_dir, "public")) or
                std.mem.eql(u8, source_dir, ".")) "" else source_dir;
            const dst_rel_path = try std.Io.Dir.path.join(allocator, &.{
                rel_base,
                entry.path,
            });
            defer allocator.free(dst_rel_path);

            const dst_abs_path = try std.Io.Dir.path.join(allocator, &.{ dest_dir, dst_rel_path });
            defer allocator.free(dst_abs_path);

            switch (entry.kind) {
                .file => {
                    if (shouldIgnorePath(dst_rel_path)) continue;

                    // Create parent directory if needed
                    if (std.Io.Dir.path.dirname(dst_abs_path)) |parent| {
                        std.Io.Dir.cwd().createDirPath(io, parent) catch |err| switch (err) {
                            error.PathAlreadyExists => {},
                            else => return err,
                        };
                    }

                    // Copy file
                    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), src_path, dest, dst_rel_path, io, .{});
                    printer.filepath(dst_rel_path);
                },
                .directory => {
                    if (shouldIgnorePath(dst_abs_path)) continue;
                    // Create directory if needed
                    std.Io.Dir.cwd().createDirPath(io, dst_abs_path) catch |err| switch (err) {
                        error.PathAlreadyExists => {},
                        else => return err,
                    };
                },
                else => continue,
            }
        }
    }
}

/// Runs the app from a snapshot so a rebuild never replaces its files while it
/// runs: Windows can't overwrite a running exe, and stack traces are symbolized
/// lazily from the exe (Linux) or the PDB beside it (Windows).
pub fn getRunnablePath(
    io: std.Io,
    allocator: std.mem.Allocator,
    program_path: []const u8,
    temp_dir: TempDir,
) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, temp_dir.path);
    const dest_dir = try cwd.openDir(io, temp_dir.path, .{});
    defer dest_dir.close(io);

    const bin_name = std.Io.Dir.path.basename(program_path);
    if (builtin.os.tag == .windows) {
        try cwd.copyFile(program_path, dest_dir, bin_name, io, .{});
        const stem_len = program_path.len - std.Io.Dir.path.extension(program_path).len;
        const pdb_path = try std.mem.concat(allocator, u8, &.{ program_path[0..stem_len], ".pdb" });
        defer allocator.free(pdb_path);
        cwd.copyFile(pdb_path, dest_dir, std.Io.Dir.path.basename(pdb_path), io, .{}) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
    } else {
        // Installs replace the exe by rename, so a hard link keeps the old inode.
        cwd.hardLink(program_path, dest_dir, bin_name, io, .{}) catch
            try cwd.copyFile(program_path, dest_dir, bin_name, io, .{});
    }
    return try std.Io.Dir.path.join(allocator, &.{ temp_dir.path, bin_name });
}

pub fn randInt(io: std.Io, comptime T: type) T {
    var x: T = undefined;
    io.random(@ptrCast(&x));
    return x;
}

/// The local cache dir a nested `zig build` uses: `--cache-dir`, ZIG_LOCAL_CACHE_DIR, then Zig's default.
pub fn localCacheDir(environ_map: *const std.process.Environ.Map, build_args: []const u8) []const u8 {
    var dir = environ_map.get("ZIG_LOCAL_CACHE_DIR") orelse "";
    var it = std.mem.tokenizeScalar(u8, build_args, ' ');
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.eql(u8, arg, "--cache-dir")) dir = it.next() orelse break;
    }
    return if (dir.len > 0) dir else CliConstant.default_local_cache_dir;
}

pub const TempDir = struct {
    path: []const u8,

    pub fn init(io: std.Io, allocator: std.mem.Allocator, cache_dir: []const u8) !TempDir {
        var name_buf: [8]u8 = undefined;
        const name = std.mem.print(&name_buf, "{x}", .{randInt(io, u32)}) catch unreachable;
        return .{
            .path = try std.Io.Dir.path.join(allocator, &.{ cache_dir, CliConstant.ziex_cache_dirname, "tmp", name }),
        };
    }

    pub fn deinit(self: *TempDir, io: std.Io, allocator: std.mem.Allocator) void {
        std.Io.Dir.cwd().deleteTree(io, self.path) catch |err| switch (err) {
            else => log.err("failed to delete temp directory: {any}", .{err}),
        };
        allocator.free(self.path);
    }
};

const std = @import("std");
const builtin = @import("builtin");
const tui = @import("../../tui/main.zig");
const log = std.log.scoped(.cli);
