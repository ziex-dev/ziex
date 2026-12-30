// Wire format: each layout's children sit in a `<?start name="o…">…<?end>` range,
// the head in `<?start name="h">`. A fetch with `Prefer: return=minimal; outlets="o… o…"`,
// listing the client's outlets, gets back `<template for="h">`, `<template for="c">` and
// `<template for="o…">` for the deepest of them this page has, then streamed `<template for="sN">` sections.
// `c` holds the links around that range that are current, so kept layouts can follow.
// Templates repeat their range's markers, since applying one consumes them. A full document is always
// a valid answer too: the client cuts the same ranges out. The client router is
// `pkg/ziex/src/navigation/segment.js`, which the build installs and injects.
const std = @import("std");
const zx = @import("../../../../../root.zig");
const tree = @import("../../../tree.zig");
const handlers = @import("../../../../server/handlers.zig");
const PageCache = @import("../../../../server/PageCache.zig");
const navigation = @import("../navigation.zig");

const Allocator = std.mem.Allocator;
const Component = zx.Component;
const Request = zx.http.Request;
const Response = zx.http.Response;
const Router = zx.Router;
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
    const name = arena.dupe(u8, outletName(&buf, shared.key)) catch return null;
    var links: Links = .{ .arena = arena, .io = io, .outlet = name };
    links.visit(page.*) catch return null;

    const parts = arena.alloc(Component, 4) catch return null;
    parts[0] = template(arena, head_name, head_range) orelse return null;
    parts[1] = template(arena, links_name, links.current.items) orelse return null;
    parts[2] = template(arena, name, body_range) orelse return null;
    // Tells a reader still waiting on streamed sections that the segment is complete.
    parts[3] = raw(arena, "<!---->");
    return .{ .element = .{ .tag = .fragment, .children = parts } };
}

// Collects the links outside `outlet` with an `aria-current`, each with how many links
// before it have its `href`. The client counts the same way.
const Links = struct {
    arena: Allocator,
    io: std.Io,
    outlet: []const u8,
    seen: std.StringHashMapUnmanaged(u32) = .empty,
    current: std.ArrayList(Component) = .empty,

    fn visit(self: *Links, component: Component) Allocator.Error!void {
        switch (component) {
            .none, .text => {},
            .@"fn" => |func| {
                // Islands keep their own links, and a cached component is the same on every page.
                if (func.isIsland() or func.caching != null or func.async == .stream) return;
                try self.visit(func.callIn(null, self.io) catch return);
            },
            .element => |elem| {
                if (elem.async == .stream) return;
                if (elem.tag == .a) try self.add(elem);
                const children = elem.children orelse return;
                if (children.len > 0 and self.isOutlet(children[0])) return;
                for (children) |child| try self.visit(child);
            },
        }
    }

    fn add(self: *Links, elem: zx.Element) Allocator.Error!void {
        const href = attribute(elem, "href") orelse return;
        const seen = try self.seen.getOrPutValue(self.arena, href, 0);
        defer seen.value_ptr.* += 1;
        const current = attribute(elem, "aria-current") orelse return;
        const attributes = try self.arena.dupe(zx.Element.Attribute, &.{
            .{ .name = "href", .value = href },
            .{ .name = "aria-current", .value = current },
            .{ .name = "data-nth", .value = try self.arena.print("{d}", .{seen.value_ptr.*}) },
        });
        try self.current.append(self.arena, .{ .element = .{ .tag = .a, .attributes = attributes } });
    }

    fn isOutlet(self: *const Links, first: Component) bool {
        if (first != .element or first.element.escaping != .none) return false;
        const children = first.element.children orelse return false;
        if (children.len != 1 or children[0] != .text) return false;
        const rest = std.mem.cutPrefix(u8, children[0].text, "<?start name=\"") orelse return false;
        return std.mem.startsWith(u8, rest, self.outlet);
    }

    fn attribute(elem: zx.Element, name: []const u8) ?[]const u8 {
        for (elem.attributes orelse return null) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }
};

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
    return std.mem.print(buf, "o{x:0>8}", .{h.final()}) catch unreachable;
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
const links_name = "c";
const head_start = "<?start name=\"" ++ head_name ++ "\">";
