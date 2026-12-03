// Full page loads, prefetched with inline Speculation Rules.
const std = @import("std");
const zx = @import("../../../../../root.zig");
const tree = @import("../../../tree.zig");
const server = @import("../../../../server/Server.zig");
const navigation = @import("../navigation.zig");

const Allocator = std.mem.Allocator;
const Component = zx.Component;

pub fn inject(arena: Allocator, io: std.Io, page: *Component) void {
    if (navigation.static) return;
    const head = tree.getElementByName(page, arena, io, .head) orelse return;
    tree.appendChild(head, arena, navigation.raw(arena, script)) catch {};
}

const script = "<script type=\"speculationrules\">" ++ rules ++ "</script>";

// Prefetch same-origin links on hover except API routes; prerender pre-rendered pages.
const rules = blk: {
    @setEvalBranchQuota(1_000_000);
    const base = navigation.base;
    var skip: []const u8 = json(base ++ "/.well-known/*");
    var prerender: []const u8 = "";
    for (server.server_app.routes) |r| {
        if (r.page == null and r.route != null) skip = skip ++ "," ++ json(base ++ r.path);
        if (r.page != null and r.rendering.prerender) {
            prerender = prerender ++ (if (prerender.len > 0) "," else "") ++ json(base ++ r.path);
        }
    }
    const prefetch =
        "\"prefetch\":[{\"where\":{\"and\":[{\"href_matches\":" ++ json(base ++ "/*") ++ "}," ++
        "{\"not\":{\"href_matches\":[" ++ skip ++ "]}}," ++
        "{\"not\":{\"selector_matches\":\"[data-reload]\"}}]},\"eagerness\":\"moderate\"}]";
    break :blk if (prerender.len == 0)
        "{" ++ prefetch ++ "}"
    else
        "{" ++ prefetch ++ ",\"prerender\":[{\"where\":{\"href_matches\":[" ++ prerender ++ "]},\"eagerness\":\"conservative\"}]}";
};

fn json(comptime s: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "\"";
        for (s) |c| out = out ++ switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            else => &[_]u8{c},
        };
        return out ++ "\"";
    }
}
