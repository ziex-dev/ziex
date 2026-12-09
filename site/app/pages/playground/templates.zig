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

pub const stubs = [_]File{
    .{ .name = "stubs/zx_info.zig", .content = @embedFile("../../playground/template/stubs/zx_info.zig") },
    .{ .name = "stubs/app_opts.zig", .content = @embedFile("../../playground/template/stubs/app_opts.zig") },
    .{ .name = "stubs/manifest.zon", .content = @embedFile("../../playground/template/stubs/manifest.zon") },
    .{ .name = "stubs/build_injections.zon", .content = @embedFile("../../playground/template/stubs/build_injections.zon") },
};

const components_page = @embedFile("../../playground/template/simple/page.zx");
