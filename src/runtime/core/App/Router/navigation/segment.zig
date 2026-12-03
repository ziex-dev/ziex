// Wire format: each layout's children sit in a `<?start name="o-…">…<?end>` range,
// the head in `<?start name="h">`. A fetch with `Prefer: return=minimal` gets back
// `<template for="h">` and `<template for="o-…">` for the deepest layout shared with
// the `Referer` page, then streamed `<template for="s-N">` sections. Templates repeat
// their range's markers, since applying one consumes them. A full document is always
// a valid answer too: the client cuts the same ranges out. The client router is
// `pkg/ziex/src/navigation/segment.js`, which the build installs and injects.
const std = @import("std");
const zx = @import("../../../../../root.zig");
const tree = @import("../../../tree.zig");
const handlers = @import("../../../../server/handlers.zig");
const Router = @import("../../Router.zig");
const navigation = @import("../navigation.zig");

const Allocator = std.mem.Allocator;
const Component = zx.Component;
const Request = zx.server.Request;
const Response = zx.server.Response;
const raw = navigation.raw;

pub fn markHead(arena: Allocator, io: std.Io, page: *Component) void {
    const head = tree.getElementByName(page, arena, io, .head) orelse return;
    tree.prependChild(head, arena, raw(arena, head_start)) catch return;
    tree.appendChild(head, arena, raw(arena, "<?end>")) catch {};
}

// `children` in the replaceable range of the layout at `key`.
pub fn outlet(arena: Allocator, key: []const u8, children: Component) Component {
    var buf: [10]u8 = undefined;
    const start = arena.print("<?start name=\"{s}\">", .{outletName(&buf, key)}) catch return children;
    const parts = arena.alloc(Component, 3) catch return children;
    parts[0] = raw(arena, start);
    parts[1] = children;
    parts[2] = raw(arena, "<?end>");
    return .{ .element = .{ .tag = .fragment, .children = parts } };
}

// A navigation fetch for the minimal representation; never a document load.
pub fn requested(req: Request) bool {
    if (req.method != .GET) return false;
    const prefer = req.headers.get("prefer") orelse return false;
    if (std.mem.find(u8, prefer, "return=minimal") == null) return false;
    const dest = req.headers.get("sec-fetch-dest") orelse return true;
    return !std.mem.eql(u8, dest, "document");
}

// Null when the page shares no layout with the `Referer` page.
pub fn partial(arena: Allocator, io: std.Io, req: Request, page: *Component, outlets: *const Router.Outlets) ?Component {
    const from = refererPath(req) orelse return null;
    const from_layers = if (Router.findRoute(from, .{ .match = .exact })) |r|
        Router.routeLayouts(r, from)
    else
        Router.pathLayouts(from);
    const shared = outlets.deepestIn(&from_layers) orelse return null;

    const head = tree.getElementByName(page, arena, io, .head) orelse return null;
    const head_children = head.element.children orelse &.{};
    const head_range = arena.alloc(Component, head_children.len + 2) catch return null;
    head_range[0] = raw(arena, head_start);
    @memcpy(head_range[1 .. head_children.len + 1], head_children);
    head_range[head_children.len + 1] = raw(arena, "<?end>");

    const body_range = arena.alloc(Component, 1) catch return null;
    body_range[0] = outlet(arena, shared.key, shared.children);

    var buf: [10]u8 = undefined;
    const parts = arena.alloc(Component, 3) catch return null;
    parts[0] = template(arena, head_name, head_range) orelse return null;
    parts[1] = template(arena, arena.dupe(u8, outletName(&buf, shared.key)) catch return null, body_range) orelse return null;
    // Tells a reader still waiting on streamed sections that the segment is complete.
    parts[2] = raw(arena, "<!---->");
    return .{ .element = .{ .tag = .fragment, .children = parts } };
}

// A partial reply depends on both request headers and is never shared.
pub fn setHeaders(res: Response) void {
    res.headers.set("Preference-Applied", "return=minimal");
    res.headers.set("Vary", "Prefer, Referer");
    res.headers.set("Cache-Control", "private, no-cache");
}

// Carries the build, so a page from another build shares no range and loads in full.
fn outletName(buf: *[10]u8, key: []const u8) []const u8 {
    var h = std.hash.Fnv1a_32.init();
    h.update(handlers.build_hex);
    h.update(key);
    return std.fmt.bufPrint(buf, "o-{x:0>8}", .{h.final()}) catch unreachable;
}

fn refererPath(req: Request) ?[]const u8 {
    const referer = req.headers.get("referer") orelse return null;
    const scheme = std.mem.find(u8, referer, "://") orelse return null;
    const rest = referer[scheme + 3 ..];
    const slash = std.mem.findScalar(u8, rest, '/') orelse return "/";
    const p = rest[slash..];
    return p[0 .. std.mem.findAny(u8, p, "?#") orelse p.len];
}

fn template(arena: Allocator, name: []const u8, children: []const Component) ?Component {
    const attrs = arena.alloc(zx.Element.Attribute, 1) catch return null;
    attrs[0] = .{ .name = "for", .value = name };
    return .{ .element = .{ .tag = .template, .attributes = attrs, .children = children } };
}

const head_name = "h";
const head_start = "<?start name=\"" ++ head_name ++ "\">";
