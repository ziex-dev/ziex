const std = @import("std");
const builtin = @import("builtin");
const zx = @import("zx");

pub const repo = "ziex-dev/ziex";
const api = "https://api.github.com/repos/" ++ repo;

pub const Person = struct {
    login: []const u8,
    avatar_url: []const u8,
    html_url: []const u8,
};

const kv_key = "github:people";
const ttl_seconds = 6 * 60 * 60;
const max_pages = 10;

// Code contributors first (by contributions), then issue/PR authors; bots dropped.
pub fn people(a: std.mem.Allocator, io: std.Io) []const Person {
    if (zx.kv.as(a, kv_key, []const Person)) |cached| {
        if (cached) |p| return p;
    } else |_| {}

    const fresh = fetchPeople(a, io) catch return &.{};
    if (fresh.len > 0) zx.kv.putAs(a, kv_key, fresh, .{ .ttl = .fromSeconds(ttl_seconds) }) catch {};
    return fresh;
}

const User = struct {
    login: []const u8,
    avatar_url: []const u8,
    html_url: []const u8,
    type: []const u8 = "User",
};
const Issue = struct { user: ?User = null };

fn fetchPeople(a: std.mem.Allocator, io: std.Io) ![]const Person {
    var out: std.ArrayList(Person) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    var page: usize = 1;
    while (page <= max_pages) : (page += 1) {
        const url = try a.print(api ++ "/contributors?per_page=100&page={d}", .{page});
        const body = httpGet(a, io, url, null) catch break;
        const users = std.json.parseFromSliceLeaky([]const User, a, body, .{ .ignore_unknown_fields = true }) catch break;
        for (users) |u| try add(a, &out, &seen, u);
        if (users.len < 100) break;
    }

    page = 1;
    while (page <= max_pages) : (page += 1) {
        const url = try a.print(api ++ "/issues?state=all&per_page=100&page={d}", .{page});
        const body = httpGet(a, io, url, null) catch break;
        const issues = std.json.parseFromSliceLeaky([]const Issue, a, body, .{ .ignore_unknown_fields = true }) catch break;
        for (issues) |i| if (i.user) |u| try add(a, &out, &seen, u);
        if (issues.len < 100) break;
    }

    return out.items;
}

fn add(a: std.mem.Allocator, out: *std.ArrayList(Person), seen: *std.StringHashMapUnmanaged(void), u: User) !void {
    if (std.mem.eql(u8, u.type, "Bot") or std.mem.endsWith(u8, u.login, "[bot]")) return;
    const gop = try seen.getOrPut(a, u.login);
    if (gop.found_existing) return;
    try out.append(a, .{ .login = u.login, .avatar_url = u.avatar_url, .html_url = u.html_url });
}

// GET a GitHub API URL; `accept` overrides the default JSON accept header.
pub fn httpGet(a: std.mem.Allocator, io: std.Io, url: []const u8, accept: ?[]const u8) ![]const u8 {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();

    var headers: std.ArrayList(std.http.Header) = .empty;
    try headers.appendSlice(a, &.{
        .{ .name = "user-agent", .value = "ziex-site" },
        .{ .name = "accept", .value = accept orelse "application/vnd.github+json" },
    });
    // Optional auth lifts the unauthenticated rate limit. Needs libc (absent on wasi).
    const token: ?[*:0]const u8 = if (builtin.link_libc) std.c.getenv("GITHUB_TOKEN") else null;
    if (token) |tok_z| {
        const tok = std.mem.span(tok_z);
        if (tok.len > 0) try headers.append(a, .{ .name = "authorization", .value = try a.print("Bearer {s}", .{tok}) });
    }

    var aw = std.Io.Writer.Allocating.init(a);
    const result = client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .redirect_behavior = @fromBackingInt(@intCast(5)),
        .response_writer = &aw.writer,
        .extra_headers = headers.items,
    }) catch return error.NetworkError;
    if (result.status != .ok) return error.HttpError;
    return aw.written();
}
