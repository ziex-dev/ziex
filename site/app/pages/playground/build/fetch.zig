// Downloads the packages Zig asks for. GitHub repositories are read straight from the
// browser: the file list from its API and the files from jsDelivr, which both allow
// cross-origin reads. Other hosts go through the site. Zig filters and hashes them.
const std = @import("std");
const zx = @import("zx");
const js = zx.client.js;
const wasi = @import("../wasi.zig");
const assets = @import("../assets.zig");

const Node = wasi.Node;
const gpa = zx.allocator;

// By URL, for this visit.
pub var fetched: std.array_hash_map.String(*Node) = .empty;
// What went wrong in this build; the next one tries again.
pub var failures: std.array_hash_map.String(anyerror) = .empty;

pub fn forgetFailures() void {
    failures.clearRetainingCapacity();
}

pub fn fetch(arena: std.mem.Allocator, url: []const u8) error{OutOfMemory}!void {
    const key = try gpa.dupe(u8, url);
    if (download(arena, url)) |dir| {
        try fetched.put(gpa, key, dir);
    } else |err| try failures.put(gpa, key, err);
}

fn download(arena: std.mem.Allocator, url: []const u8) !*Node {
    const location = try parseUrl(arena, url);
    // Only what's pinned to a commit is kept between visits; a branch or tag may move.
    if (location.github) |repo| {
        const dir = try Node.newDir(gpa);
        // The tarball below also covers what GitHub's rate limit or jsDelivr's size limit refuse.
        if (fromGithub(arena, repo, dir)) |_| return dir else |_| {}
    }
    const top = try Node.newDir(gpa);
    try wasi.untarGz(top, try assets.fetchPackage(arena, location.tarball, location.pinned));
    // Archives usually hold one directory with everything in it.
    if (top.children.count() == 1 and top.children.values()[0].kind == .dir) return top.children.values()[0];
    return top;
}

const Repo = struct { owner: []const u8, name: []const u8, ref: []const u8 };
const Location = struct { tarball: []const u8, pinned: bool = false, github: ?Repo = null };

// `git+https://<host>/<owner>/<repo>?ref=<ref>#<commit>`, or the URL of a tarball.
fn parseUrl(arena: std.mem.Allocator, url: []const u8) !Location {
    const git = std.mem.cutPrefix(u8, url, "git+https://") orelse {
        if (!std.mem.startsWith(u8, url, "https://")) return error.UnsupportedUrl;
        return .{ .tarball = url };
    };
    const location, const commit = std.mem.cutScalar(u8, git, '#') orelse .{ git, "" };
    const repo_url, const query = std.mem.cutScalar(u8, location, '?') orelse .{ location, "" };
    const ref = if (commit.len > 0) commit else std.mem.cutPrefix(u8, query, "ref=") orelse "HEAD";
    var parts = std.mem.tokenizeScalar(u8, repo_url, '/');
    const host = parts.next() orelse return error.UnsupportedUrl;
    const owner = parts.next() orelse return error.UnsupportedUrl;
    const raw_name = parts.next() orelse return error.UnsupportedUrl;
    if (parts.next() != null) return error.UnsupportedUrl;
    const name = std.mem.cutSuffix(u8, raw_name, ".git") orelse raw_name;
    const pinned = isCommit(ref);
    if (std.mem.eql(u8, host, "github.com")) return .{
        .tarball = try arena.print("https://codeload.github.com/{s}/{s}/tar.gz/{s}", .{ owner, name, ref }),
        .pinned = pinned,
        .github = .{ .owner = owner, .name = name, .ref = ref },
    };
    if (std.mem.eql(u8, host, "codeberg.org")) return .{
        .tarball = try arena.print("https://codeberg.org/{s}/{s}/archive/{s}.tar.gz", .{ owner, name, ref }),
        .pinned = pinned,
    };
    if (std.mem.eql(u8, host, "gitlab.com")) return .{
        .tarball = try arena.print("https://gitlab.com/{s}/{s}/-/archive/{s}/{s}.tar.gz", .{ owner, name, ref, name }),
        .pinned = pinned,
    };
    return error.UnsupportedUrl;
}

fn isCommit(ref: []const u8) bool {
    if (ref.len != 40) return false;
    for (ref) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

const Tree = struct {
    tree: []const Entry,
    truncated: bool = false,

    const Entry = struct { path: []const u8, mode: []const u8, type: []const u8 };
};

fn fromGithub(arena: std.mem.Allocator, repo: Repo, top: *Node) !void {
    // Branches and tags may move, and jsDelivr caches them for hours.
    const commit = if (isCommit(repo.ref)) repo.ref else blk: {
        const url = try arena.print("https://api.github.com/repos/{s}/{s}/commits/{s}", .{ repo.owner, repo.name, repo.ref });
        break :blk (try json(struct { sha: []const u8 }, arena, url, false)).sha;
    };
    const tree = try json(Tree, arena, try arena.print(
        "https://api.github.com/repos/{s}/{s}/git/trees/{s}?recursive=1",
        .{ repo.owner, repo.name, commit },
    ), true);
    if (tree.truncated) return error.PackageTooLarge;

    const base = try arena.print("https://cdn.jsdelivr.net/gh/{s}/{s}@{s}/", .{ repo.owner, repo.name, commit });
    // Only the files the package lists; Zig drops the others anyway.
    const included: []const []const u8 = for (tree.tree) |entry| {
        if (!std.mem.eql(u8, entry.path, "build.zig.zon")) continue;
        const source = try assets.fetchFiles(arena, &.{try fileUrl(arena, base, entry.path)});
        break (try zon(struct { paths: []const []const u8 = &.{} }, arena, source[0])).paths;
    } else &.{};

    var paths: std.ArrayList([]const u8) = .empty;
    var urls: std.ArrayList([]const u8) = .empty;
    for (tree.tree) |entry| {
        if (!std.mem.eql(u8, entry.type, "blob") or !includes(included, entry.path)) continue;
        if (std.mem.eql(u8, entry.mode, "120000")) return error.SymLink;
        try paths.append(arena, entry.path);
        try urls.append(arena, try fileUrl(arena, base, entry.path));
    }
    for (paths.items, try assets.fetchFiles(arena, urls.items)) |path, data| try top.writePath(path, data);
}

fn includes(included: []const []const u8, path: []const u8) bool {
    if (included.len == 0) return true;
    for (included) |raw| {
        const p = std.mem.trimEnd(u8, raw, "/");
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, path)) return true;
        if (std.mem.startsWith(u8, path, p) and path[p.len] == '/') return true;
    }
    return false;
}

fn fileUrl(arena: std.mem.Allocator, base: []const u8, path: []const u8) ![]const u8 {
    return arena.print("{s}{f}", .{ base, std.fmt.alt(std.Uri.Component{ .raw = path }, .formatPath) });
}

fn json(comptime T: type, arena: std.mem.Allocator, url: []const u8, keep: bool) !T {
    return std.json.parseFromSliceLeaky(T, arena, try assets.fetchFile(arena, url, keep), .{ .ignore_unknown_fields = true });
}

// Only the fields of `T`.
pub fn zon(comptime T: type, arena: std.mem.Allocator, source: []const u8) !T {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{
        .gpa = gpa,
        .arena = arena,
        .source = try arena.dupeSentinel(u8, source, 0),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    });
}

// Zig suggests a random fingerprint for a bad one; this keeps it the same from run to run.
var fingerprint_seed: ?u32 = null;

pub fn seed() u32 {
    if (fingerprint_seed == null) {
        const math = js.global.get(js.Object, "Math") catch return 0;
        defer math.deinit();
        fingerprint_seed = @intFromFloat((math.call(f64, "random", .{}) catch 0) * std.math.maxInt(u32));
    }
    return fingerprint_seed.?;
}
