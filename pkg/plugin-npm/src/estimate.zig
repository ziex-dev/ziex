const std = @import("std");
const builtin = @import("builtin");
const Omit = @import("NpmInstallConfig.zig").Omit;

const Value = std.json.Value;

/// Tarballs npm is expected to fetch, from the lockfile; 0 when unknown.
/// `installed` skips packages already in node_modules (npm install reuses them).
pub fn tarballCount(
    arena: std.mem.Allocator,
    io: std.Io,
    project_dir: []const u8,
    omit: []const Omit,
    installed: bool,
) usize {
    const lock = readPackages(arena, io, project_dir, "npm-shrinkwrap.json") orelse
        readPackages(arena, io, project_dir, "package-lock.json") orelse return 0;
    const hidden = if (installed) readPackages(arena, io, project_dir, "node_modules/.package-lock.json") else null;

    // Keyed by name@version: the same tarball can be installed at several paths but is fetched once.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var it = lock.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const pkg = switch (entry.value_ptr.*) {
            .object => |o| o,
            else => continue,
        };
        if (key.len == 0 or flag(pkg, "inBundle") or flag(pkg, "link")) continue;
        if (!matches(pkg.get("os"), hostOs()) or !matches(pkg.get("cpu"), hostCpu()) or !matches(pkg.get("libc"), hostLibc())) continue;
        // Optional deps without a platform constraint usually belong to skipped platform packages.
        if (flag(pkg, "optional") and pkg.get("os") == null and pkg.get("cpu") == null) continue;
        if (omitted(pkg, omit)) continue;
        if (hidden) |h| if (sameIntegrity(pkg, h.get(key))) continue;
        seen.put(arena, tarballId(arena, key, pkg) catch return 0, {}) catch return 0;
    }
    return seen.count();
}

/// "node_modules/a/node_modules/@s/b" + version -> "@s/b@1.0.0"; `resolved` is often omitted.
fn tarballId(arena: std.mem.Allocator, key: []const u8, pkg: std.json.ObjectMap) ![]const u8 {
    const marker = "node_modules/";
    const name = if (std.mem.findLast(u8, key, marker)) |i| key[i + marker.len ..] else key;
    const version = pkg.get("version") orelse return key;
    if (version != .string) return key;
    return arena.print("{s}@{s}", .{ name, version.string });
}

fn readPackages(arena: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) ?std.json.ObjectMap {
    const path = std.fs.path.join(arena, &.{ dir, name }) catch return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch return null;
    const root = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch return null;
    if (root != .object) return null;
    const packages = root.object.get("packages") orelse return null;
    return if (packages == .object) packages.object else null;
}

fn flag(pkg: std.json.ObjectMap, name: []const u8) bool {
    const v = pkg.get(name) orelse return false;
    return v == .bool and v.bool;
}

fn omitted(pkg: std.json.ObjectMap, omit: []const Omit) bool {
    for (omit) |o| switch (o) {
        .dev => if (flag(pkg, "dev")) return true,
        .optional => if (flag(pkg, "optional")) return true,
        .peer => if (flag(pkg, "peer")) return true,
    };
    return false;
}

fn sameIntegrity(pkg: std.json.ObjectMap, other: ?Value) bool {
    const o = other orelse return false;
    if (o != .object) return false;
    const a = pkg.get("integrity") orelse pkg.get("version") orelse return false;
    const b = o.object.get("integrity") orelse o.object.get("version") orelse return false;
    return a == .string and b == .string and std.mem.eql(u8, a.string, b.string);
}

/// npm os/cpu/libc semantics: any listed value matches, `!value` excludes.
fn matches(list: ?Value, host: ?[]const u8) bool {
    const l = list orelse return true;
    if (l != .array) return true;
    const h = host orelse return true;
    var has_positive = false;
    for (l.array.items) |item| {
        if (item != .string) continue;
        const s = item.string;
        if (s.len > 0 and s[0] == '!') {
            if (std.mem.eql(u8, s[1..], h)) return false;
        } else {
            has_positive = true;
            if (std.mem.eql(u8, s, h)) return true;
        }
    }
    return !has_positive;
}

fn hostOs() ?[]const u8 {
    return switch (builtin.os.tag) {
        .macos => "darwin",
        .linux => "linux",
        .windows => "win32",
        .freebsd => "freebsd",
        .openbsd => "openbsd",
        .netbsd => "netbsd",
        .illumos => "sunos",
        else => null,
    };
}

fn hostCpu() ?[]const u8 {
    return switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        .x86 => "ia32",
        .arm => "arm",
        .powerpc64le => "ppc64",
        .s390x => "s390x",
        .riscv64 => "riscv64",
        .loongarch64 => "loong64",
        .mips64el => "mips64el",
        else => null,
    };
}

fn hostLibc() ?[]const u8 {
    if (builtin.os.tag != .linux) return null;
    return if (builtin.abi.isMusl()) "musl" else "glibc";
}
