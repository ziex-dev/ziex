// Brings live DOM in line with freshly rendered markup in place, keeping scroll, focus and form
// state: matching nodes are updated, the rest inserted or removed. Client wasm only.
const std = @import("std");
const js = @import("../../runtime/client/js.zig");

const Allocator = std.mem.Allocator;

const NodeType = enum(u32) { element = 1, text = 3, comment = 8, _ };
const Tag = enum { SCRIPT, LINK, META, INPUT, SELECT, TEXTAREA, other };

// Nodes for which it returns true (the overlay) are left alone.
pub const Skip = *const fn (node: js.Object) bool;

const Ctx = struct {
    a: Allocator,
    doc: js.Object,
    skip: Skip,
};

// Updates `doc` from `next`, a parsed `Document`.
pub fn document(a: Allocator, doc: js.Object, next: js.Object, skip: Skip) !void {
    const ctx: Ctx = .{ .a = a, .doc = doc, .skip = skip };
    const root = try doc.get(js.Object, "documentElement");
    defer root.deinit();
    const next_root = try next.get(js.Object, "documentElement");
    defer next_root.deinit();
    try syncAttributes(ctx, root, next_root);

    if (try doc.get(?js.Object, "head")) |head| {
        defer head.deinit();
        if (try next.get(?js.Object, "head")) |next_head| {
            defer next_head.deinit();
            try children(ctx, head, next_head);
        }
    }
    const body = try doc.get(js.Object, "body");
    defer body.deinit();
    const next_body = try next.get(js.Object, "body");
    defer next_body.deinit();
    try element(ctx, body, next_body);

    const title = try next.getAlloc(js.String, a, "title");
    if (!std.mem.eql(u8, title, try doc.getAlloc(js.String, a, "title"))) try doc.set("title", title);
}

// Updates `cur`'s children to the nodes of `html`.
pub fn content(a: Allocator, doc: js.Object, cur: js.Object, html: []const u8) !void {
    const template = try doc.call(js.Object, "createElement", .{js.string("template")});
    defer template.deinit();
    try template.set("innerHTML", js.string(html));
    const fragment = try template.get(js.Object, "content");
    defer fragment.deinit();
    try children(.{ .a = a, .doc = doc, .skip = never }, cur, fragment);
}

fn never(_: js.Object) bool {
    return false;
}

fn element(ctx: Ctx, cur: js.Object, next: js.Object) anyerror!void {
    if (try preserved(cur, next)) return;
    try syncAttributes(ctx, cur, next);
    try syncFormState(ctx, cur, next);
    try children(ctx, cur, next);
}

fn children(ctx: Ctx, cur: js.Object, next: js.Object) anyerror!void {
    const array = try js.global.get(js.Object, "Array");
    defer array.deinit();
    const next_nodes = try next.get(js.Object, "childNodes");
    defer next_nodes.deinit();
    const list = try array.call(js.Object, "from", .{next_nodes});
    defer list.deinit();
    const count = try list.get(usize, "length");

    var cursor = try cur.get(?js.Object, "firstChild");
    defer if (cursor) |c| c.deinit();

    for (0..count) |i| {
        const child = js.Object{ .value = list.value.at(i) };
        defer child.deinit();

        var match: ?js.Object = null;
        if (cursor) |c| if (try canMorph(ctx, c, child)) {
            match = .{ .value = c.value.dup() };
        };
        if (match == null) if (try key(ctx, child)) |k| {
            match = try keyed(ctx, cur, k, child);
        };

        const m = match orelse {
            const live = try liveNode(ctx, child);
            defer live.deinit();
            try cur.call(void, "insertBefore", .{ live, cursor });
            continue;
        };
        defer m.deinit();
        if (cursor != null and try same(m, cursor.?)) {
            const after = try m.get(?js.Object, "nextSibling");
            try node(ctx, m, child);
            cursor.?.deinit();
            cursor = after;
        } else {
            try cur.call(void, "insertBefore", .{ m, cursor });
            try node(ctx, m, child);
        }
    }

    while (cursor) |c| {
        const after = try c.get(?js.Object, "nextSibling");
        if (!ctx.skip(c)) try cur.call(void, "removeChild", .{c});
        c.deinit();
        cursor = after;
    }
}

fn node(ctx: Ctx, cur: js.Object, next: js.Object) anyerror!void {
    const kind = try nodeType(cur);
    if (kind != try nodeType(next)) return replace(ctx, cur, next);
    switch (kind) {
        .text, .comment => {
            const want = try next.getAlloc(js.String, ctx.a, "textContent");
            if (!std.mem.eql(u8, want, try cur.getAlloc(js.String, ctx.a, "textContent"))) try cur.set("textContent", want);
        },
        .element => {
            const tag = try tagName(ctx, cur);
            if (!std.mem.eql(u8, tag, try tagName(ctx, next))) return replace(ctx, cur, next);
            switch (tagOf(tag)) {
                .SCRIPT => if (!std.mem.eql(u8, try scriptSignature(ctx, cur), try scriptSignature(ctx, next))) try replace(ctx, cur, next),
                else => try element(ctx, cur, next),
            }
        },
        _ => {},
    }
}

fn replace(ctx: Ctx, cur: js.Object, next: js.Object) !void {
    const live = try liveNode(ctx, next);
    defer live.deinit();
    try cur.call(void, "replaceWith", .{live});
}

// A copy of `next` for this document; scripts are created anew so they run.
fn liveNode(ctx: Ctx, next: js.Object) anyerror!js.Object {
    if (try nodeType(next) != .element) return next.call(js.Object, "cloneNode", .{true});
    if (tagOf(try tagName(ctx, next)) == .SCRIPT) {
        const fresh = try ctx.doc.call(js.Object, "createElement", .{js.string("script")});
        try copyAttributes(ctx, fresh, next);
        try fresh.set("textContent", try next.getAlloc(js.String, ctx.a, "textContent"));
        return fresh;
    }
    const clone = try next.call(js.Object, "cloneNode", .{false});
    const kids = try next.get(js.Object, "childNodes");
    defer kids.deinit();
    for (0..try kids.get(usize, "length")) |i| {
        const kid = js.Object{ .value = kids.value.at(i) };
        defer kid.deinit();
        const live = try liveNode(ctx, kid);
        defer live.deinit();
        try clone.call(void, "appendChild", .{live});
    }
    return clone;
}

fn syncAttributes(ctx: Ctx, cur: js.Object, next: js.Object) !void {
    for (try attributeNames(ctx, cur)) |name| {
        if (!try next.call(bool, "hasAttribute", .{name})) try cur.call(void, "removeAttribute", .{name});
    }
    try copyAttributes(ctx, cur, next);
}

fn copyAttributes(ctx: Ctx, dst: js.Object, src: js.Object) !void {
    for (try attributeNames(ctx, src)) |name| {
        const value = try src.callAlloc(js.String, ctx.a, "getAttribute", .{name});
        const have = try dst.callAlloc(?js.String, ctx.a, "getAttribute", .{name});
        if (have == null or !std.mem.eql(u8, have.?, value)) try dst.call(void, "setAttribute", .{ name, value });
    }
}

fn attributeNames(ctx: Ctx, el: js.Object) ![]const []const u8 {
    const names = try el.call(js.Object, "getAttributeNames", .{});
    defer names.deinit();
    const out = try ctx.a.alloc([]const u8, try names.get(usize, "length"));
    for (out, 0..) |*name, i| {
        const v = names.value.at(i);
        defer v.deinit();
        name.* = try v.string(ctx.a);
    }
    return out;
}

fn syncFormState(ctx: Ctx, cur: js.Object, next: js.Object) !void {
    switch (tagOf(try tagName(ctx, cur))) {
        .INPUT => {
            const kind = try cur.getAlloc(js.String, ctx.a, "type");
            if (std.mem.eql(u8, kind, "checkbox") or std.mem.eql(u8, kind, "radio")) {
                return cur.set("checked", try next.get(bool, "checked"));
            }
        },
        .SELECT => return cur.set("value", try next.getAlloc(js.String, ctx.a, "value")),
        .TEXTAREA => {},
        else => return,
    }
    // Leave what is being typed.
    if (try ctx.doc.get(?js.Object, "activeElement")) |active| {
        defer active.deinit();
        if (try same(active, cur)) return;
    }
    const value = try next.getAlloc(js.String, ctx.a, "value");
    if (!std.mem.eql(u8, value, try cur.getAlloc(js.String, ctx.a, "value"))) try cur.set("value", value);
}

fn preserved(cur: js.Object, next: js.Object) !bool {
    const name = js.string("data-zx-preserve");
    return try cur.call(bool, "hasAttribute", .{name}) and try next.call(bool, "hasAttribute", .{name});
}

fn canMorph(ctx: Ctx, cur: js.Object, next: js.Object) !bool {
    if (ctx.skip(cur)) return false;
    const kind = try nodeType(cur);
    if (kind != try nodeType(next)) return false;
    if (kind != .element) return true;
    if (!std.mem.eql(u8, try tagName(ctx, cur), try tagName(ctx, next))) return false;
    const ck = try key(ctx, cur);
    const nk = try key(ctx, next);
    if (ck == null or nk == null) return ck == null and nk == null;
    return std.mem.eql(u8, ck.?, nk.?);
}

// The child of `parent` with key `k` that can take `next`'s place.
fn keyed(ctx: Ctx, parent: js.Object, k: []const u8, next: js.Object) !?js.Object {
    const kids = try parent.get(js.Object, "childNodes");
    defer kids.deinit();
    for (0..try kids.get(usize, "length")) |i| {
        const kid = js.Object{ .value = kids.value.at(i) };
        const kk = try key(ctx, kid);
        if (kk != null and std.mem.eql(u8, kk.?, k) and try canMorph(ctx, kid, next)) return kid;
        kid.deinit();
    }
    return null;
}

fn key(ctx: Ctx, n: js.Object) !?[]const u8 {
    if (try nodeType(n) != .element) return null;
    const id = try n.getAlloc(js.String, ctx.a, "id");
    if (id.len > 0) return try ctx.a.print("id:{s}", .{id});
    switch (tagOf(try tagName(ctx, n))) {
        .SCRIPT => return try ctx.a.print("script:{s}", .{try scriptSignature(ctx, n)}),
        .LINK => {
            const rel = try attr(ctx, n, "rel");
            const href = try attr(ctx, n, "href");
            if (rel.len == 0 and href.len == 0) return null;
            return try ctx.a.print("link:{s}:{s}", .{ rel, href });
        },
        .META => inline for (.{ "name", "property", "charset" }) |name| {
            const v = try attr(ctx, n, name);
            if (v.len > 0) return try ctx.a.print("meta:{s}", .{v});
        },
        else => {},
    }
    return null;
}

fn scriptSignature(ctx: Ctx, script: js.Object) ![]const u8 {
    const src = try attr(ctx, script, "src");
    const kind = try attr(ctx, script, "type");
    const text = if (src.len > 0) "" else try script.getAlloc(js.String, ctx.a, "textContent");
    return ctx.a.print("{s}:{s}:{s}", .{ kind, src, text });
}

fn attr(ctx: Ctx, el: js.Object, name: []const u8) ![]const u8 {
    return (try el.callAlloc(?js.String, ctx.a, "getAttribute", .{name})) orelse "";
}

fn nodeType(n: js.Object) !NodeType {
    return @fromBackingInt(@intCast(try n.get(u32, "nodeType")));
}

fn tagName(ctx: Ctx, el: js.Object) ![]const u8 {
    return el.getAlloc(js.String, ctx.a, "tagName");
}

fn tagOf(name: []const u8) Tag {
    return std.meta.stringToEnum(Tag, name) orelse .other;
}

fn same(a: js.Object, b: js.Object) !bool {
    return a.call(bool, "isSameNode", .{b});
}
