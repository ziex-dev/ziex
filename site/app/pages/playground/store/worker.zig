// The playground's saved state, in OPFS through `zx.io.Web` (a Worker, so plain `std.Io.Dir`):
//   playground/settings.zon
//   playground/state.zon                    the open project
//   playground/projects/<id>/...            its files, as-is
//   playground/projects/<id>/.files.zon     tab order
//   playground/projects/<id>/.session.zon   requests, output, preview
//   playground/projects/<id>/zig-out/       the last build (written by ../worker.zig)
// A project's id is its template's, `shared-<name>-<hash>` for an opened link, or its name.
// ZON, so fields can be
// added or dropped without breaking old saves.
const std = @import("std");
const zx = @import("zx");
const tpl = @import("../templates.zig");
const share = @import("../../home/share.zig");

pub const File = tpl.File;

/// What the preview shows: a page, or a response's text.
pub const Preview = struct {
    ok: bool,
    /// Build steps, compiler errors and server logs.
    log: []const u8,
    kind: Kind = .none,
    status: u16 = 0,
    content_type: []const u8 = "",
    /// `Name: value` lines.
    headers: []const u8 = "",
    /// An HTML document for the iframe (`kind == .html`) or a response body.
    body: []const u8 = "",

    pub const Kind = enum(u8) { none, html, text };
};

pub const Settings = struct {
    auto_save: bool = true,
    auto_save_ms: u32 = 1000,
    format_on_save: bool = true,
    run_on_save: bool = false,
    persist: bool = true,
    show_zig: bool = false,
    presentation: bool = false,
    hide_nav: bool = true,
    camera: bool = false,
    // A camera's `deviceId`; empty for the browser's default.
    camera_device: []const u8 = "",
    camera_width: u32 = 360,
    camera_layout: CameraLayout = .terminal,
    camera_pane_width: u32 = 320,
    camera_shape: CameraShape = .rounded,
    ziggy: ZiggyPlace = .off,
    bar_ziggy: bool = true,
    frame: Frame = .free,
    record_mic: bool = true,
    auto_zoom: AutoZoom = .off,
    zoom_smoothness: ZoomSmoothness = .smooth,
    zoom_follow: ZoomFollow = .balanced,
    // Seconds without input before the camera fills the frame; 0 never.
    talk_after_s: u32 = 0,
    talk_shape: TalkShape = .square,
    camera_float: CameraFloat = .zoomed,
    float_corner: FloatCorner = .br,
    float_size: FloatSize = .medium,
    float_shape: FloatShape = .same,
    output_quality: OutputQuality = .qhd,
};

// Where the camera shows: beside the output, in a tab next to it, or in a pane of its own.
pub const CameraLayout = enum { terminal, tab, pane };

pub const CameraShape = enum { square, rounded, round, circle };

// Ziggy walks on the camera's top edge or along its bottom.
pub const ZiggyPlace = enum { off, top, bottom };

// How far recordings zoom in on what you're doing.
pub const AutoZoom = enum { off, low, high };

pub const ZoomSmoothness = enum { snappy, smooth, cinematic };
pub const ZoomFollow = enum { close, balanced, loose };

// In recordings and presenting, the camera as a bubble in a corner.
pub const CameraFloat = enum { off, zoomed, always };
pub const FloatCorner = enum { br, bl, tr, tl };
pub const FloatSize = enum { small, medium, large };
// `same` keeps the camera's own shape.
pub const FloatShape = enum { same, square, rounded, round, circle };
// The talking view: full frame, or inset with rounded corners. A circle can't fill a frame.
pub const TalkShape = enum { square, rounded, round };

// Recording and presenting resolution: 1080p, 1440p or 4K.
pub const OutputQuality = enum { hd, qhd, uhd };

// The recording's shape.
pub const Frame = enum { free, landscape, portrait, square, classic };

pub const Session = struct {
    active: []const u8 = "",
    http: bool = false,
    method: []const u8 = "GET",
    request_headers: []const u8 = "",
    request_body: []const u8 = "",
    history: []const []const u8 = &.{},
    history_at: u32 = 0,
    log: []const u8 = "",
    failed: bool = false,
    panel_open: bool = false,
    panel_height: u32 = 200,
    preview: Preview = .{ .ok = true, .log = "" },
};

pub const Project = struct {
    session: Session = .{},
    files: []const File = &.{},
};

pub const Saved = struct {
    settings: Settings = .{},
    // The open project's id, and that project when it has files.
    current: []const u8 = "",
    project: ?Project = null,
    // Ids of every saved project.
    projects: []const []const u8 = &.{},
};

const State = struct { current: []const u8 = "" };

const settings_path = "playground/settings.zon";
const state_path = "playground/state.zon";
const projects_dir = "playground/projects";
const max_size = 64 << 20;

pub fn load(a: std.mem.Allocator, io: std.Io) error{LoadFailed}!Saved {
    return readSaved(a, io) catch |err| {
        std.log.err("load: {t}", .{err});
        return error.LoadFailed;
    };
}

fn readSaved(a: std.mem.Allocator, io: std.Io) !Saved {
    const state = readZon(State, a, io, state_path) orelse State{};
    return .{
        .settings = readZon(Settings, a, io, settings_path) orelse .{},
        .current = state.current,
        .project = if (validId(state.current)) try readProject(a, io, state.current) else null,
        .projects = try listProjects(a, io),
    };
}

pub fn loadProject(a: std.mem.Allocator, io: std.Io, id: []const u8) error{LoadFailed}!?Project {
    return readProject(a, io, id) catch |err| {
        std.log.err("load project: {t}", .{err});
        return error.LoadFailed;
    };
}

fn readProject(a: std.mem.Allocator, io: std.Io, id: []const u8) !?Project {
    if (!validId(id)) return null;
    var files: std.ArrayList(File) = .empty;
    const order = readZon([]const []const u8, a, io, try projectPath(a, id, ".files.zon")) orelse &.{};
    for (order) |name| {
        if (!validName(name)) continue;
        const content = std.Io.Dir.cwd().readFileAlloc(io, try projectPath(a, id, name), a, .limited(max_size)) catch continue;
        try files.append(a, .{ .name = name, .content = content });
    }
    if (files.items.len == 0) return null;
    return .{
        .session = readZon(Session, a, io, try projectPath(a, id, ".session.zon")) orelse .{},
        // Projects saved before apps were single files.
        .files = try tpl.toApp(a, files.items),
    };
}

// Files in a `#data=` share payload.
pub fn openShare(a: std.mem.Allocator, data: []const u8) error{InvalidShare}![]const File {
    return decodeShare(a, data) catch |err| {
        std.log.err("open share: {t}", .{err});
        return error.InvalidShare;
    };
}

fn decodeShare(a: std.mem.Allocator, data: []const u8) ![]const File {
    const files = try share.decode(a, data);
    const out = try a.alloc(File, files.count());
    for (out, files.keys(), files.values()) |*f, k, v| f.* = .{ .name = k, .content = v };
    return tpl.toApp(a, out);
}

// The `#data=` payload for `files`.
pub fn shareData(a: std.mem.Allocator, files: []const File) error{ShareFailed}![]const u8 {
    return encodeShare(a, files) catch |err| {
        std.log.err("share: {t}", .{err});
        return error.ShareFailed;
    };
}

fn encodeShare(a: std.mem.Allocator, files: []const File) ![]const u8 {
    const names = try a.alloc([]const u8, files.len);
    const contents = try a.alloc([]const u8, files.len);
    for (files, names, contents) |f, *n, *c| {
        n.* = f.name;
        c.* = f.content;
    }
    return share.encodePairs(a, names, contents);
}

pub fn saveSettings(a: std.mem.Allocator, io: std.Io, settings: Settings) error{SaveFailed}!void {
    return writeSettings(a, io, settings) catch |err| {
        std.log.err("save settings: {t}", .{err});
        return error.SaveFailed;
    };
}

fn writeSettings(a: std.mem.Allocator, io: std.Io, settings: Settings) !void {
    try writeZon(a, io, settings_path, settings);
}

// Also makes `id` the project the page opens with.
pub fn saveSession(a: std.mem.Allocator, io: std.Io, id: []const u8, session: Session) error{SaveFailed}!void {
    return writeSession(a, io, id, session) catch |err| {
        std.log.err("save session: {t}", .{err});
        return error.SaveFailed;
    };
}

fn writeSession(a: std.mem.Allocator, io: std.Io, id: []const u8, session: Session) !void {
    if (!validId(id)) return error.InvalidProject;
    try writeZon(a, io, try projectPath(a, id, ".session.zon"), session);
    try writeZon(a, io, state_path, State{ .current = id });
}

/// Also makes `id` the project the page opens with.
pub fn saveFiles(a: std.mem.Allocator, io: std.Io, id: []const u8, files: []const File) error{SaveFailed}!void {
    return writeFiles(a, io, id, files) catch |err| {
        std.log.err("save files: {t}", .{err});
        return error.SaveFailed;
    };
}

fn writeFiles(a: std.mem.Allocator, io: std.Io, id: []const u8, files: []const File) !void {
    if (!validId(id)) return error.InvalidProject;
    var names: std.ArrayList([]const u8) = .empty;
    for (files) |f| {
        if (f.readonly or !validName(f.name)) continue;
        try writeAtomic(io, try projectPath(a, id, f.name), f.content);
        try names.append(a, f.name);
    }
    try writeZon(a, io, try projectPath(a, id, ".files.zon"), names.items);
    try prune(a, io, try projectPath(a, id, ""), names.items);
    // The open project: a reload opens it even before its session is saved.
    try writeZon(a, io, state_path, State{ .current = id });
}

// Every project goes; settings stay.
pub fn clear(a: std.mem.Allocator, io: std.Io) void {
    removeTree(a, io, projects_dir) catch {};
    std.Io.Dir.cwd().deleteFile(io, state_path) catch {};
}

fn listProjects(a: std.mem.Allocator, io: std.Io) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, projects_dir, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var ids: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory and validId(entry.name)) try ids.append(a, try a.dupe(u8, entry.name));
    }
    return ids.items;
}

const kept_links = 10;

// Deletes the links opened longest ago, but none the user edited. Returns the projects left.
pub fn pruneShared(a: std.mem.Allocator, io: std.Io, current: []const u8) error{LoadFailed}![]const []const u8 {
    return dropLinks(a, io, current) catch |err| {
        std.log.err("prune: {t}", .{err});
        return error.LoadFailed;
    };
}

fn dropLinks(a: std.mem.Allocator, io: std.Io, current: []const u8) ![]const []const u8 {
    const Link = struct {
        id: []const u8,
        opened: std.Io.Timestamp,

        fn newer(_: void, x: @This(), y: @This()) bool {
            return x.opened.nanoseconds > y.opened.nanoseconds;
        }
    };
    var links: std.ArrayList(Link) = .empty;
    for (try listProjects(a, io)) |id| {
        if (!std.mem.startsWith(u8, id, tpl.shared_prefix) or std.mem.eql(u8, id, current)) continue;
        const project = (try readProject(a, io, id)) orelse continue;
        if (!std.mem.endsWith(u8, id, try a.print("-{x:0>16}", .{tpl.hash(project.files)}))) continue;
        const session = std.Io.Dir.cwd().statFile(io, try projectPath(a, id, ".session.zon"), .{}) catch continue;
        try links.append(a, .{ .id = id, .opened = session.mtime });
    }
    std.mem.sort(Link, links.items, {}, Link.newer);
    for (links.items[@min(links.items.len, kept_links - 1)..]) |link|
        try removeTree(a, io, try std.mem.concat(a, u8, &.{ projects_dir, "/", link.id }));
    return listProjects(a, io);
}

// Drops the project's files that are no longer tabs (closed or renamed), then the
// directories left empty. Metadata and `zig-out` stay.
fn prune(a: std.mem.Allocator, io: std.Io, root: []const u8, keep: []const []const u8) !void {
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var stale: std.ArrayList([]const u8) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(a);
    defer walker.deinit(io);
    while (try walker.next(io)) |entry| {
        if (!validName(entry.path)) continue;
        switch (entry.kind) {
            .directory => try dirs.append(a, try a.dupe(u8, entry.path)),
            .file => for (keep) |name| {
                if (std.mem.eql(u8, name, entry.path)) break;
            } else try stale.append(a, try a.dupe(u8, entry.path)),
            else => {},
        }
    }
    for (stale.items) |path| dir.deleteFile(io, path) catch {};
    deleteDirs(io, dir, dirs.items);
}

// `Dir.deleteTree` needs PATH_MAX, which freestanding lacks.
fn removeTree(a: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    {
        var dir = cwd.openDir(io, path, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var dirs: std.ArrayList([]const u8) = .empty;
        var walker = try dir.walk(a);
        defer walker.deinit(io);
        while (try walker.next(io)) |entry| switch (entry.kind) {
            .directory => try dirs.append(a, try a.dupe(u8, entry.path)),
            else => dir.deleteFile(io, entry.path) catch {},
        };
        deleteDirs(io, dir, dirs.items);
    }
    cwd.deleteDir(io, path) catch {};
}

// Children come after their parents in a walk; non-empty ones just fail.
fn deleteDirs(io: std.Io, dir: std.Io.Dir, dirs: []const []const u8) void {
    var i = dirs.len;
    while (i > 0) {
        i -= 1;
        dir.deleteDir(io, dirs[i]) catch {};
    }
}

fn projectPath(a: std.mem.Allocator, id: []const u8, name: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ projects_dir, "/", id, "/", name });
}

fn readZon(comptime T: type, a: std.mem.Allocator, io: std.Io, path: []const u8) ?T {
    const source = std.Io.Dir.cwd().readFileAllocOptions(io, path, a, .limited(max_size), .of(u8), 0) catch return null;
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{
        .gpa = a,
        .arena = a,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch null;
}

fn writeZon(a: std.mem.Allocator, io: std.Io, path: []const u8, value: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.zon.stringify.serialize(value, .{}, &out.writer);
    try writeAtomic(io, path, out.written());
}

fn writeAtomic(io: std.Io, path: []const u8, data: []const u8) !void {
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data);
    try file.replace(io);
}

fn validId(id: []const u8) bool {
    if (id.len == 0 or id[0] == '.') return false;
    return std.mem.findAny(u8, id, "/\\") == null;
}

// Project files only: no metadata (`.x`, but `.env*` is the user's), build output or escaping the project.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '/' or std.mem.find(u8, name, "..") != null) return false;
    if (std.mem.eql(u8, name, "zig-out") or std.mem.startsWith(u8, name, "zig-out/")) return false;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |seg| if (seg.len > 0 and seg[0] == '.' and !tpl.isEnv(name)) return false;
    return true;
}
