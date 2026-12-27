// The playground's editors: the open file, the Zig it becomes and a response's body, with
// highlighting and the language server in workers.
const std = @import("std");
const zx = @import("zx");
const editor = @import("editor");
const pretty = @import("pretty.zig");
const sourcemap = @import("sourcemap.zig");
const js = zx.client.js;
const core = editor.core;
const dom = editor.dom;
const View = editor.View;
const Buffer = editor.Buffer;
const Server = editor.Server;
const Language = editor.Language;
const gpa = zx.allocator;

const syntax = zx.worker(@import("../syntax/worker.zig"));
const tools = zx.worker(@import("../tools/worker.zig"));

pub const Place = editor.features.Place;

pub const File = struct { content: []const u8, readonly: bool };

pub const Hooks = struct {
    change: *const fn (name: []const u8, text: []const u8) void,
    // From 0, in UTF-16 units.
    cursor: *const fn (line: usize, col: usize) void,
    run: *const fn () void,
    format: *const fn () void,
    save: *const fn () void,
    openFile: *const fn (path: []const u8, Place) void,
    // A file of the project, for edits to those that aren't open.
    find: *const fn (name: []const u8) ?File,
};

const Task = union(enum) {
    run,
    format,
    save,
    open: struct { path: []const u8, place: Place },
};

const State = struct {
    hooks: Hooks,
    view: *View,
    server: *Server,
    listeners: dom.Listeners = .{},
    buffers: std.ArrayList(*Buffer) = .empty,
    // Changing a buffer to what the page has, which it needn't be told.
    loading: bool = false,
    zig: ?Pane = null,

    // Work that may suspend, away from the events and answers that asked for it.
    tasks: std.ArrayList(Task) = .empty,
    tasks_timer: dom.Timer(State, runTasks) = .{},

    // For the language server, one at a time so its answers keep their order.
    messages: std.ArrayList([]const u8) = .empty,
    messages_timer: dom.Timer(State, sendMessages) = .{},
    sending: bool = false,
    restart_timer: dom.Timer(State, restart) = .{},
    crashes: u32 = 0,
    crashed_at: f64 = 0,
};

const Pane = struct {
    view: *View,
    buffer: *Buffer,

    fn mount(host: js.Value, buffer: *Buffer, options: View.Options) ?Pane {
        const view = View.mount(host, options) catch {
            buffer.destroy();
            return null;
        };
        view.show(buffer);
        return .{ .view = view, .buffer = buffer };
    }

    fn isIn(self: Pane, host: js.Value) bool {
        const el: dom.Element = .{ .h = host };
        return el.contains(self.view.root.h);
    }

    fn deinit(self: Pane) void {
        self.view.destroy();
        self.buffer.destroy();
    }
};

var state: ?*State = null;
// Works without the rest.
var response: ?Pane = null;

const highlighter: View.Highlighter = .{ .highlight = highlight, .close = closeHighlight };

const scheme = "file:///";

pub fn mount(host: js.Value, hooks: Hooks) !void {
    const s = try gpa.create(State);
    errdefer gpa.destroy(s);
    const view = try View.mount(host, .{
        .ctx = s,
        .label = "Code",
        .highlighter = highlighter,
        .actions = &actions,
        .moved = moved,
        .open = openPlace,
        .openLink = openLink,
        .format = askFormat,
    });
    errdefer view.destroy();
    s.* = .{ .hooks = hooks, .view = view, .server = try .create(.{ .ctx = s, .send = send, .root_uri = scheme, .load = load, .keep = keep }) };
    state = s;
    // Page-wide, so it never opens the browser's save dialog.
    s.listeners.on(dom.window(), "keydown", s, onKey, .{ .capture = true });
    s.server.start() catch |err| std.log.warn("language server: {t}", .{err});
}

const actions = [_]View.Action{
    .init("Run", "Mod-Enter", runAction),
    .init("Run the Project", "F5", runAction),
};

// --- The open file --- //

pub fn open(name: []const u8, text: []const u8, readonly: bool) void {
    const s = state orelse return;
    const b = blk: {
        if (bufferOf(s, name)) |b| {
            if (b.model.options.read_only == readonly) {
                setModel(s, b, text, false);
                break :blk b;
            }
            close(name);
        }
        break :blk add(s, name, text, readonly) orelse return;
    };
    s.view.show(b);
    // The server knows the file that is shown, and those it changed since.
    for (s.buffers.items) |other| if (other != b) s.server.detach(other);
    attach(s, b);
    s.server.shown(b);
}

fn add(s: *State, name: []const u8, text: []const u8, readonly: bool) ?*Buffer {
    const uri = gpa.print(scheme ++ "{s}", .{name}) catch return null;
    defer gpa.free(uri);
    const b = Buffer.create(uri, text, Language.of(name), .{ .read_only = readonly }) catch return null;
    b.watcher = .{ .ctx = s, .changed = changed };
    s.buffers.append(gpa, b) catch {
        b.destroy();
        return null;
    };
    return b;
}

fn attach(s: *State, b: *Buffer) void {
    if (b.model.language != &Language.zx and b.model.language != &Language.zig) return;
    s.server.attach(b, "zig") catch |err| std.log.warn("language server: {t}", .{err});
}

fn nameOf(b: *const Buffer) []const u8 {
    return b.uri[scheme.len..];
}

fn bufferOf(s: *const State, name: []const u8) ?*Buffer {
    for (s.buffers.items) |b| if (std.mem.eql(u8, nameOf(b), name)) return b;
    return null;
}

fn setModel(s: *State, b: *Buffer, text: []const u8, undoable: bool) void {
    s.loading = true;
    defer s.loading = false;
    b.model.setText(text, .{ .undoable = undoable, .force = true }) catch {};
}

pub fn goTo(place: Place) void {
    const s = state orelse return;
    const b = s.view.buffer orelse return;
    const pos = b.posOf(place);
    s.view.select(pos, pos, .center);
    s.view.focus();
}

pub fn setText(name: []const u8, text: []const u8) void {
    const s = state orelse return;
    setModel(s, bufferOf(s, name) orelse return, text, true);
}

pub fn close(name: []const u8) void {
    const s = state orelse return;
    for (s.buffers.items, 0..) |b, i| if (std.mem.eql(u8, nameOf(b), name)) {
        _ = s.buffers.swapRemove(i);
        s.server.detach(b);
        return b.destroy();
    };
}

fn changed(ctx: ?*anyopaque, b: *Buffer) void {
    const s = of(ctx);
    if (!s.loading) s.hooks.change(nameOf(b), b.model.text.all());
}

fn moved(ctx: ?*anyopaque, view: *View) void {
    const b = view.buffer orelse return;
    const text = &b.model.text;
    const head = b.model.primary().head;
    const line = text.lineAt(head);
    of(ctx).hooks.cursor(line, core.unicode.utf16Len(text.slice(text.lineStart(line), head)));
}

fn of(ctx: ?*anyopaque) *State {
    return @ptrCast(@alignCast(ctx.?));
}

// --- Its Zig --- //

// `name` is the source of `code`, which is just a message if there is none.
pub fn showZig(host: js.Value, name: []const u8, code: []const u8) void {
    const s = state orelse return;
    // Next to its source, so relative imports resolve; a name no project file uses.
    const uri = gpa.print(scheme ++ "{s}.transpiled.zig", .{std.mem.cutSuffix(u8, name, ".zx") orelse name}) catch return;
    defer gpa.free(uri);
    if (s.zig) |z| {
        if (z.isIn(host) and std.mem.eql(u8, z.buffer.uri, uri)) return setModel(s, z.buffer, code, false);
        hideZig();
    }
    const b = Buffer.create(uri, code, if (name.len > 0) &Language.zig else &Language.plain, .{ .read_only = true }) catch return;
    s.zig = .mount(host, b, .{ .ctx = s, .label = "Transpiled code", .highlighter = highlighter, .open = openPlace, .openLink = openLink });
    if (s.zig != null) attach(s, b);
}

pub fn hideZig() void {
    const s = state orelse return;
    const z = s.zig orelse return;
    s.zig = null;
    s.server.detach(z.buffer);
    z.deinit();
}

// Marks what the source's cursor is on, and scrolls there. In UTF-16 units.
pub fn linkZig(range: ?sourcemap.Range) void {
    const s = state orelse return;
    const z = s.zig orelse return;
    const r = range orelse return z.buffer.setMarks(&.{}) catch {};
    const line: u32 = @intCast(r.line);
    const from = z.buffer.posOf(.{ .uri = "", .line = line, .character = @intCast(r.start), .unit = .utf16 });
    const to = z.buffer.posOf(.{ .uri = "", .line = line, .character = @intCast(r.end), .unit = .utf16 });
    if (to <= from) return z.buffer.setMarks(&.{}) catch {};
    z.buffer.setMarks(&.{.{ .from = from, .to = to, .class = "pg-linked" }}) catch return;
    z.view.select(from, from, .center);
}

// --- Responses --- //

pub fn showResponse(host: js.Value, text: []const u8, content_type: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const kind = pretty.languageOf(content_type, text);
    const body = pretty.format(arena.allocator(), kind, text) catch text;
    const b = Buffer.create("response:", body, switch (kind) {
        .json => &Language.json,
        .html => &Language.html,
        .css => &Language.css,
        .text => &Language.plain,
    }, .{ .read_only = true }) catch return;
    if (response) |*r| {
        if (r.isIn(host)) {
            const old = r.buffer;
            r.view.show(b);
            r.buffer = b;
            return old.destroy();
        }
        r.deinit();
    }
    response = .mount(host, b, .{ .label = "Response body", .highlighter = highlighter, .guides = false, .active_line = false, .wrap = true });
}

// --- Highlighting --- //

fn highlight(_: ?*anyopaque, arena: std.mem.Allocator, request: core.highlight.Request) anyerror!core.highlight.Response {
    return syntax.highlight(arena, request);
}

fn closeHighlight(_: ?*anyopaque, id: u32) void {
    syntax.close(id) catch {};
}

// --- What the page does --- //

fn later(s: *State, task: Task) void {
    s.tasks.append(gpa, task) catch return;
    s.tasks_timer.start(s, 0);
}

fn runTasks(s: *State) void {
    while (s.tasks.items.len > 0) switch (s.tasks.orderedRemove(0)) {
        .run => s.hooks.run(),
        .format => s.hooks.format(),
        .save => s.hooks.save(),
        .open => |o| {
            defer gpa.free(o.path);
            s.hooks.openFile(o.path, o.place);
        },
    };
}

fn runAction(ctx: ?*anyopaque, _: *View) void {
    later(of(ctx), .run);
}

fn askFormat(ctx: ?*anyopaque, _: *View) void {
    later(of(ctx), .format);
}

fn onKey(s: *State, e: dom.Event) void {
    if (!(e.flag("metaKey") or e.flag("ctrlKey")) or e.flag("shiftKey") or e.flag("altKey")) return;
    const key = e.string(gpa, "key");
    defer gpa.free(key);
    if (!std.ascii.eqlIgnoreCase(key, "s")) return;
    e.prevent();
    later(s, .save);
}

fn openPlace(ctx: ?*anyopaque, _: *View, place: Place) void {
    const target = targetOf(place.uri) orelse return;
    var at = place;
    at.uri = "";
    at.preview = "";
    later(of(ctx), .{ .open = .{ .path = target.path, .place = at } });
}

// Local sources (`file:///zx/src/x.zig#L12C5`, `lib/std/...`) open here, the rest in a new tab.
fn openLink(ctx: ?*anyopaque, _: *View, url: []const u8) void {
    if (targetOf(url)) |t| return later(of(ctx), .{ .open = .{ .path = t.path, .place = t.place } });
    if (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://"))
        dom.window().call("open", .{ url, "_blank", "noopener,noreferrer" });
}

const Target = struct { path: []const u8, place: Place };

// Its path is owned by `gpa`.
fn targetOf(url: []const u8) ?Target {
    const raw, const hash = std.mem.cutScalar(u8, url, '#') orelse .{ url, "" };
    const encoded = std.mem.cutPrefix(u8, raw, "file://") orelse blk: {
        if (std.mem.findScalar(u8, raw, ':') != null) return null;
        for ([_][]const u8{ ".zig", ".zx", ".zon", ".mdzx", ".css", ".html", ".md" }) |ext| {
            if (std.mem.endsWith(u8, raw, ext)) break :blk raw;
        }
        return null;
    };
    const buf = gpa.dupe(u8, std.mem.trimStart(u8, encoded, "/")) catch return null;
    defer gpa.free(buf);
    const path = gpa.dupe(u8, std.Uri.percentDecodeInPlace(buf)) catch return null;
    // `L12C5` or `12:5`, from 1.
    const place = std.mem.trimStart(u8, hash, "Ll");
    const line, const col = if (std.mem.findAny(u8, place, ":Cc")) |i| .{ place[0..i], place[i + 1 ..] } else .{ place, "" };
    return .{ .path = path, .place = .{ .uri = "", .line = fromOne(line), .character = fromOne(col) } };
}

fn fromOne(digits: []const u8) u32 {
    return (std.fmt.parseInt(u32, digits, 10) catch return 0) -| 1;
}

// --- The language server --- //

fn send(ctx: ?*anyopaque, _: *Server, message: []const u8) anyerror!void {
    const s = of(ctx);
    const copy = try gpa.dupe(u8, message);
    errdefer gpa.free(copy);
    try s.messages.append(gpa, copy);
    if (!s.sending) s.messages_timer.start(s, 0);
}

fn sendMessages(s: *State) void {
    if (s.sending) return;
    s.sending = true;
    defer s.sending = false;
    while (s.messages.items.len > 0) {
        const m = s.messages.orderedRemove(0);
        defer gpa.free(m);
        const replies = tools.lsp(gpa, m) catch |err| return crash(s, err);
        defer gpa.free(replies);
        for (replies) |r| {
            s.server.receive(r);
            gpa.free(r);
        }
    }
}

// Tried again, unless it keeps happening.
fn crash(s: *State, err: anyerror) void {
    std.log.warn("language server: {t}", .{err});
    const now = dom.now();
    if (now - s.crashed_at > 60_000) s.crashes = 0;
    s.crashed_at = now;
    s.crashes += 1;
    for (s.messages.items) |m| gpa.free(m);
    s.messages.clearRetainingCapacity();
    s.server.client.disconnected();
    if (s.crashes <= 5) s.restart_timer.start(s, 1000);
}

fn restart(s: *State) void {
    s.server.restart() catch |err| std.log.warn("language server: {t}", .{err});
}

fn load(ctx: ?*anyopaque, _: *Server, uri: []const u8) ?*Buffer {
    const s = of(ctx);
    const t = targetOf(uri) orelse return null;
    defer gpa.free(t.path);
    const file = s.hooks.find(t.path) orelse return null;
    if (file.readonly) return null;
    const b = bufferOf(s, t.path) orelse add(s, t.path, file.content, false) orelse return null;
    setModel(s, b, file.content, false);
    attach(s, b);
    return b;
}

// Tags confuse ZLS.
fn keep(_: ?*anyopaque, _: *const Buffer, message: []const u8) bool {
    return !std.mem.eql(u8, message, "expected expression, found '<'");
}
