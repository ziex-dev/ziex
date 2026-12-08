// Wire format: each layout's children sit in a `<?start name="o-…">…<?end>` range,
// the head in `<?start name="h">`. A fetch with `Prefer: return=minimal; outlets="o-… o-…"`,
// listing the client's outlets, gets back `<template for="h">` and `<template for="o-…">`
// for the deepest of them this page has, then streamed `<template for="s-N">` sections.
// Templates repeat their range's markers, since applying one consumes them. A full document is always
// a valid answer too: the client cuts the same ranges out. The client router is
// `pkg/ziex/src/navigation/segment.js`, which the build installs and injects.
const std = @import("std");
const zx = @import("../../../../../root.zig");
const tree = @import("../../../tree.zig");
const handlers = @import("../../../../server/handlers.zig");
const PageCache = @import("../../../../server/PageCache.zig");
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

// Null when the page shares no outlet with the client.
pub fn partial(arena: Allocator, io: std.Io, req: Request, page: *Component, outlets: *const Router.Outlets) ?Component {
    const have = clientOutlets(req) orelse return null;
    const shared = for (outlets.items[0..outlets.len]) |o| {
        var buf: [10]u8 = undefined;
        if (hasToken(have, outletName(&buf, o.key))) break o;
    } else return null;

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

// A partial reply depends on `Prefer`, so it stays out of shared caches; the browser
// keeps it for the route's `caching` TTL.
pub fn setHeaders(arena: Allocator, res: Response, route: *const zx.server.App.Route) void {
    res.headers.set("Preference-Applied", "return=minimal");
    res.headers.set("Vary", "Prefer");
    const ttl = PageCache.routeTtl(route) catch 0;
    const cc = if (ttl == 0) "private, no-cache" else arena.print("private, max-age={d}", .{ttl}) catch "private, no-cache";
    res.headers.set("Cache-Control", cc);
}

// Carries the build, so a page from another build shares no range and loads in full.
fn outletName(buf: *[10]u8, key: []const u8) []const u8 {
    var h = std.hash.Fnv1a_32.init();
    h.update(handlers.build_hex);
    h.update(key);
    return std.fmt.bufPrint(buf, "o-{x:0>8}", .{h.final()}) catch unreachable;
}

// The space-separated value of `Prefer`'s `outlets` parameter.
fn clientOutlets(req: Request) ?[]const u8 {
    const prefer = req.headers.get("prefer") orelse return null;
    const param = "outlets=\"";
    const start = (std.mem.find(u8, prefer, param) orelse return null) + param.len;
    const len = std.mem.findScalar(u8, prefer[start..], '"') orelse return null;
    return prefer[start..][0..len];
}

fn hasToken(list: []const u8, token: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |t| if (std.mem.eql(u8, t, token)) return true;
    return false;
}

fn template(arena: Allocator, name: []const u8, children: []const Component) ?Component {
    const attrs = arena.alloc(zx.Element.Attribute, 1) catch return null;
    attrs[0] = .{ .name = "for", .value = name };
    return .{ .element = .{ .tag = .template, .attributes = attrs, .children = children } };
}

const head_name = "h";
const head_start = "<?start name=\"" ++ head_name ++ "\">";
