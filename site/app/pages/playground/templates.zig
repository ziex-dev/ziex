//! Playground starter templates, served by app/routes/templates.json.
const std = @import("std");
const util = @import("../reference/util.zig");

pub const File = struct {
    name: []const u8,
    content: []const u8,
    /// A library source opened from a hover link: shown, never built, shared or saved.
    readonly: bool = false,
    // Edited since the last save.
    dirty: bool = false,
};

pub const Template = struct {
    id: []const u8,
    label: []const u8,
    files: []const File,
};

// The id of a shared link's project: this, a name and the `hash` of the link's files.
pub const shared_prefix = "shared-";

// `.env`, `.env.local`, ...: at the top of a project, as the server reads them.
pub fn isEnv(name: []const u8) bool {
    return std.mem.eql(u8, name, ".env") or (std.mem.startsWith(u8, name, ".env.") and std.mem.findScalar(u8, name, '/') == null);
}

/// Identifies a project's contents, so a build is reused only for the same files.
pub fn hash(items: []const File) u64 {
    var h = std.hash.Wyhash.init(0);
    for (items) |f| {
        h.update(f.name);
        h.update(&.{0});
        h.update(f.content);
        h.update(&.{0});
    }
    return h.final();
}

/// The app's `main`, which every build gets and no tab shows.
pub const app_main: File = .{ .name = "app/main.zig", .content = @embedFile("../../playground/template/app/main.zig") };

pub const default_build: File = .{ .name = "build.zig", .content = @embedFile("../../playground/template/app/build.zig") };
pub const default_zon: File = .{ .name = "build.zig.zon", .content = @embedFile("../../playground/template/build/build.zig.zon") };

/// What a build adds when the project doesn't have it.
pub const defaults = [_]File{ app_main, default_build, default_zon };

/// Where the preview finds ziex's JS and the client wasm.
pub const runtime_url = "/assets/playground/init.js";
pub const client_url = "/assets/_/app.pg.wasm";

/// The template the page opens with (also rendered on the server).
pub const default_id = "app";
pub const default_files = [_]File{
    .{ .name = "app/pages/layout.zx", .content = app_layout },
    .{ .name = "app/pages/page.zx", .content = app_page },
    .{ .name = "app/pages/about/page.zx", .content = app_about },
    .{ .name = "app/routes/api/route.zig", .content = app_api },
};

pub fn all(a: std.mem.Allocator) ![]const Template {
    var list: std.ArrayList(Template) = .empty;

    try list.append(a, .{ .id = default_id, .label = "App", .files = &default_files });
    try list.append(a, try example(a, "hello", "Hello", &.{
        .{ .name = "page.zx", .content = @embedFile("../../playground/template/hello/pages/page.zx") },
        .{ .name = "style.css", .content = @embedFile("../../playground/template/hello/pages/style.css") },
    }));
    try list.append(a, try example(a, "client-events", "Client events", &.{
        .{ .name = "page.zx", .content = @embedFile("../../playground/template/client-events/pages/page.zx") },
    }));
    try list.append(a, try example(a, "server-event", "Server event", &.{
        .{ .name = "page.zx", .content = @embedFile("../../playground/template/server-event/pages/page.zx") },
    }));
    try list.append(a, try example(a, "server-action", "Server action", &.{
        .{ .name = "page.zx", .content = @embedFile("../../playground/template/server-action/pages/page.zx") },
    }));
    try list.append(a, try example(a, "kv", "KV", &.{
        .{ .name = "page.zx", .content = @embedFile("../../playground/template/kv/pages/page.zx") },
    }));
    try list.append(a, try example(a, "database", "Database", &.{
        .{ .name = "page.zx", .content = @embedFile("../../playground/template/database/page.zx") },
    }));
    try list.append(a, .{ .id = "websocket", .label = "WebSocket", .files = &.{
        .{ .name = "app/pages/page.zx", .content = @embedFile("../../playground/template/websocket/page.zx") },
        .{ .name = "app/pages/ChatRoom.zx", .content = @embedFile("../../playground/template/websocket/ChatRoom.zx") },
        .{ .name = "app/routes/ws/route.zig", .content = @embedFile("../../playground/template/websocket/route.zig") },
    } });
    try list.append(a, .{ .id = "streaming", .label = "Streaming", .files = &.{
        .{ .name = "app/pages/page.zx", .content = @embedFile("../../playground/template/streaming/page.zx") },
        .{ .name = "app/routes/ticks/route.zig", .content = @embedFile("../../playground/template/streaming/route.zig") },
    } });
    try list.append(a, try example(a, "queue", "Queue", &.{
        .{ .name = "page.zx", .content = @embedFile("../../playground/template/queue/page.zx") },
        .{ .name = "queue.zig", .content = @embedFile("../../playground/template/queue/queue.zig") },
    }));
    try list.append(a, try example(a, "worker", "Web Worker", &.{
        .{ .name = "page.zx", .content = @embedFile("../../playground/template/worker/page.zx") },
        .{ .name = "worker.zig", .content = @embedFile("../../playground/template/worker/worker.zig") },
    }));
    try list.append(a, .{ .id = "build", .label = "Build", .files = &.{
        .{ .name = "app/pages/layout.zx", .content = @embedFile("../../playground/template/build/pages/layout.zx") },
        .{ .name = "app/pages/page.zx", .content = @embedFile("../../playground/template/build/pages/page.zx") },
        .{ .name = "build.zig", .content = @embedFile("../../playground/template/build/build.zig") },
        .{ .name = "build.zig.zon", .content = @embedFile("../../playground/template/build/build.zig.zon") },
    } });
    try list.append(a, .{ .id = "kit", .label = "Kit", .files = &.{
        .{ .name = "app/pages/layout.zx", .content = @embedFile("../../playground/template/kit/pages/layout.zx") },
        .{ .name = "app/pages/page.zx", .content = @embedFile("../../playground/template/kit/pages/page.zx") },
        .{ .name = "build.zig", .content = @embedFile("../../playground/template/kit/build.zig") },
        .{ .name = "build.zig.zon", .content = @embedFile("../../playground/template/kit/build.zig.zon") },
    } });

    // Feature examples without client rendering.
    const snippets = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "Learn: greeting", "greeting", "Greeting" },
        .{ "Learn: markup", "markup", "Markup" },
        .{ "Learn: text expression", "text", "Text" },
        .{ "Learn: format expression", "format", "Format" },
        .{ "Learn: conditional", "conditional", "Conditional" },
        .{ "Learn: switch", "switch", "Switch" },
        .{ "Learn: list", "list", "List" },
        .{ "Learn: props", "props", "Props" },
        .{ "Learn: fragment", "fragment", "Fragment" },
        .{ "Learn: children", "children", "Children" },
        .{ "Learn: dynamic attributes", "attributes", "Attributes" },
        .{ "Expressions", "expressions", "Expressions" },
        .{ "Builtin Attributes: escaping", "escaping", "Escaping" },
    };
    for (snippets) |s| {
        try list.append(a, .{ .id = s[1], .label = s[2], .files = try toApp(a, &.{
            .{ .name = "Playground.zx", .content = try section(a, s[0]) },
        }) });
    }

    // Feature examples as apps.
    try list.append(a, .{ .id = "routing", .label = "Routing", .files = try files(a, &.{
        .{ .name = "app/pages/layout.zx", .content = try section(a, "File System Routing: layout") },
        .{ .name = "app/pages/page.zx", .content = try section(a, "File System Routing: page") },
    }) });
    try list.append(a, .{ .id = "layout", .label = "Layout", .files = try files(a, &.{
        .{ .name = "app/pages/layout.zx", .content = try section(a, "Learn: layout") },
        .{ .name = "app/pages/page.zx", .content = try section(a, "Learn: page") },
    }) });
    try list.append(a, try pageOnly(a, "client", "Client rendering", "Client-side Rendering"));
    try list.append(a, .{ .id = "api", .label = "API route", .files = try files(a, &.{
        .{ .name = "app/pages/layout.zx", .content = try section(a, "Learn: layout") },
        .{ .name = "app/pages/page.zx", .content = try section(a, "Learn: page") },
        .{ .name = "app/routes/api/route.zig", .content = try section(a, "Learn: api route") },
    }) });
    try list.append(a, try pageOnly(a, "click", "Click", "Learn: onclick"));
    try list.append(a, try pageOnly(a, "state", "State", "Learn: state management"));

    return list.toOwnedSlice(a);
}

/// A project from before apps: top-level files, `Playground.zx` rendering its components.
/// The files move under `app/pages/`, with a page that renders `Playground.zx`.
pub fn toApp(a: std.mem.Allocator, items: []const File) ![]const File {
    for (items) |f| if (std.mem.startsWith(u8, f.name, "app/")) return items;
    var out: std.ArrayList(File) = .empty;
    var has_page = false;
    for (items) |f| {
        if (std.mem.eql(u8, f.name, "main.zig")) continue;
        has_page = has_page or std.mem.eql(u8, f.name, "page.zx");
        try out.append(a, .{ .name = try std.mem.concat(a, u8, &.{ "app/pages/", f.name }), .content = f.content });
    }
    if (!has_page) try out.insert(a, 0, .{ .name = "app/pages/page.zx", .content = components_page });
    return out.toOwnedSlice(a);
}

/// A one-page example: `items` under `app/pages/` (a layout is optional).
fn example(a: std.mem.Allocator, id: []const u8, label: []const u8, items: []const File) !Template {
    var out: std.ArrayList(File) = .empty;
    for (items) |f| try out.append(a, .{ .name = try std.mem.concat(a, u8, &.{ "app/pages/", f.name }), .content = f.content });
    return .{ .id = id, .label = label, .files = try out.toOwnedSlice(a) };
}

fn pageOnly(a: std.mem.Allocator, id: []const u8, label: []const u8, name: []const u8) !Template {
    return .{ .id = id, .label = label, .files = try files(a, &.{
        .{ .name = "app/pages/page.zx", .content = try section(a, name) },
    }) };
}

fn files(a: std.mem.Allocator, items: []const File) ![]const File {
    return a.dupe(File, items);
}

/// A `// --- name ---` section of the feature examples, with the imports it needs.
fn section(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    const body = std.mem.trim(u8, util.extractSection(a, examples_source, name), " \t\n\r");
    if (std.mem.find(u8, body, "@import(\"zx\")") != null) return body;
    if (std.mem.find(u8, body, "std.") != null)
        return a.print("{s}\n\nconst std = @import(\"std\");\nconst zx = @import(\"zx\");\n", .{body});
    return a.print("{s}\n\nconst zx = @import(\"zx\");\n", .{body});
}

const examples_source = @embedFile("../examples/feature_examples.zx");

const app_layout = @embedFile("../../playground/template/app/pages/layout.zx");
const app_page = @embedFile("../../playground/template/app/pages/page.zx");
const app_about = @embedFile("../../playground/template/app/pages/about/page.zx");
const app_api = @embedFile("../../playground/template/app/routes/api/route.zig");

const components_page = @embedFile("../../playground/template/simple/page.zx");
