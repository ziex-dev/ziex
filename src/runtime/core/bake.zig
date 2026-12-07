// Renders static comptime subtrees to HTML at compile time (server only), so
// `render` writes them in one go. Must produce exactly what
// runtime/server/render.zig writes; tested in test/core/comptime.zig.
const std = @import("std");
const zx = @import("../../root.zig");
const html = @import("../../util/html.zig");

const Component = zx.Component;
const Element = zx.Element;

// Bakes each largest static subtree of a comptime tree; no-op off the server.
// Child indices are kept, so slot paths still hold.
pub fn apply(comptime c: Component) Component {
    comptime {
        if (zx.platform.role != .server or c != .element) return c;
        var elem = c.element;
        // One level down too: injecting into `<head>` re-renders the root but keeps `<body>`.
        if (elem.static) return .{ .element = attach(elem, 1) };
        const children = elem.children orelse return c;
        var copy: [children.len]Component = undefined;
        for (children, 0..) |child, i| copy[i] = apply(child);
        const final = copy;
        elem.children = &final;
        return .{ .element = elem };
    }
}

fn attach(comptime elem: Element, comptime depth: usize) Element {
    var e = elem;
    const baked: Element.Baked = .{ .markup = markup(elem), .base = base() };
    e.baked = &baked;
    if (depth == 0) return e;
    const children = elem.children orelse return e;
    var copy: [children.len]Component = undefined;
    for (children, 0..) |child, i| copy[i] = if (child == .element) .{ .element = attach(child.element, depth - 1) } else child;
    const final = copy;
    e.children = &final;
    return e;
}

// The app's base path, which `href`/`src`/`action` get prefixed with.
fn base() ?[]const u8 {
    return html.normalizeBasePathForPrefixing(@import("app_opts").app_base_path);
}

fn markup(comptime elem: Element) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000_000);
        var counter: Sink = .{};
        counter.element(elem);
        var buf: [counter.len]u8 = undefined;
        var out: Sink = .{ .buf = &buf };
        out.element(elem);
        const final = buf;
        return &final;
    }
}

// Measures on a first pass (no `buf`), then writes.
const Sink = struct {
    buf: ?[]u8 = null,
    len: usize = 0,

    fn put(s: *Sink, comptime bytes: []const u8) void {
        if (s.buf) |b| @memcpy(b[s.len..][0..bytes.len], bytes);
        s.len += bytes.len;
    }

    fn element(s: *Sink, comptime elem: Element) void {
        if (elem.tag != .fragment) {
            s.put("<" ++ elem.tagName());
            for (elem.attributes orelse &.{}) |attr| {
                const name = if (std.mem.eql(u8, attr.name, "defaultValue")) "value" else attr.name;
                s.put(" " ++ name);
                const value = attr.value orelse continue;
                s.put("=\"");
                const prefixable = std.mem.eql(u8, attr.name, "href") or
                    std.mem.eql(u8, attr.name, "src") or
                    std.mem.eql(u8, attr.name, "action");
                if (comptime base()) |nb| if (prefixable and html.shouldPrefixPathWithBasePath(nb, value)) s.put(nb);
                s.put(html.escaped(value, true));
                s.put("\"");
            }
            s.put(if (!elem.tag.isSelf() or elem.tag.isVoid()) ">" else " />");
        }
        for (elem.children orelse &.{}) |child| switch (child) {
            .none => {},
            .text => |text| s.put(if (elem.escaping == .none) text else html.escaped(text, false)),
            .element => |e| s.element(e),
            .component_fn => unreachable,
        };
        if (elem.tag != .fragment and !elem.tag.isSelf() and !elem.tag.isVoid()) s.put("</" ++ elem.tagName() ++ ">");
    }
};
