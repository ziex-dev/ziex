// `.speculative`: full page loads, sped up with inline Speculation Rules.
const std = @import("std");
const zx = @import("../../../../../root.zig");
const tree = @import("../../../tree.zig");
const server = @import("../../../../server/Server.zig");
const navigation = @import("../navigation.zig");
const selector = @import("selector.zig");

const Allocator = std.mem.Allocator;
const Component = zx.Component;
const Speculative = zx.Page.Options.Navigation.Speculative;

pub fn inject(arena: Allocator, io: std.Io, page: *Component, s: Speculative) void {
    if (navigation.static) return;
    const html = switch (pick(s.prefetch)) {
        inline else => |p| switch (pick(s.prerender)) {
            inline else => |q| comptime script(p, q),
        },
    };
    if (html.len == 0) return;
    const head = tree.getElementByName(page, arena, io, .head) orelse return;
    tree.appendChild(head, arena, navigation.raw(arena, html)) catch {};
}

// A rule as a comptime-switchable value.
const Pick = enum { off, immediate, eager, moderate, conservative };

fn pick(rule: ?Speculative.Rule) Pick {
    const r = rule orelse return .off;
    return switch (r.eagerness) {
        inline else => |e| @field(Pick, @tagName(e)),
    };
}

fn script(comptime prefetch: Pick, comptime prerender: Pick) []const u8 {
    @setEvalBranchQuota(1_000_000);
    const base = navigation.base;
    // A selector, as Safari matches URL patterns against every link on each change of the page.
    var links: []const u8 = "[href^=\"" ++ base ++ "/\"]:not([href^=\"//\"],[data-reload]," ++ selector.to(base ++ "/.well-known/*");
    var prerendered: []const u8 = "";
    for (server.app.routes) |r| {
        if (r.page == null and r.route != null) links = links ++ "," ++ selector.to(base ++ r.path);
        if (r.page != null and r.rendering.prerender) {
            prerendered = prerendered ++ (if (prerendered.len > 0) "," else "") ++ json(base ++ r.path);
        }
    }
    var actions: []const u8 = "";
    if (prefetch != .off) actions = actions ++
        "\"prefetch\":[{\"where\":{\"selector_matches\":" ++ json(links ++ ")") ++ "},\"eagerness\":\"" ++ @tagName(prefetch) ++ "\"}]";
    if (prerender != .off and prerendered.len > 0) actions = actions ++
        (if (actions.len > 0) "," else "") ++
        "\"prerender\":[{\"where\":{\"href_matches\":[" ++ prerendered ++ "]},\"eagerness\":\"" ++ @tagName(prerender) ++ "\"}]";
    return if (actions.len == 0) "" else "<script type=\"speculationrules\">{" ++ actions ++ "}</script>";
}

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
