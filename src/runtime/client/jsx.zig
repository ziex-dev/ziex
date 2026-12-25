const std = @import("std");
const zx = @import("../../root.zig");
const js = @import("js.zig");

// EXPERIMENTAL: a component written in JSX (React, Preact, Solid, ...), by its exported name.
//
//     pub const Counter = zx.client.jsx("Counter", struct { initial: i32 });
//     <Counter @client initial={3} />
//
// It renders `<jsx-counter>`, which the app's own bundle mounts with `define` from `ziex/jsx`
// once the browser has the props.
pub fn component(comptime name: []const u8, comptime Props: type) fn (std.mem.Allocator, Props) std.mem.Allocator.Error!zx.Component {
    return struct {
        const tag = "jsx-" ++ lower(name);

        fn render(allocator: std.mem.Allocator, props: Props) std.mem.Allocator.Error!zx.Component {
            var element: zx.Element = .{ .tag = .custom, .custom_tag = tag };
            if (zx.platform.role == .client) element.attributes = try allocator.dupe(zx.Element.Attribute, &.{
                .{ .name = "jsxProps", .value = try handOver(allocator, props) },
            });
            return .{ .element = element };
        }
    }.render;
}

fn lower(comptime name: []const u8) *const [name.len:0]u8 {
    comptime {
        var out: [name.len:0]u8 = undefined;
        for (&out, name) |*c, n| c.* = std.ascii.toLower(n);
        const result = out;
        return &result;
    }
}

var handed_over: u32 = 0;

// Leaves `props` as an object on `globalThis` for the element to take, and returns the key.
// The key is set as a DOM property, so the element itself stays bare; each render has its own.
fn handOver(allocator: std.mem.Allocator, props: anytype) std.mem.Allocator.Error![]const u8 {
    handed_over +%= 1;
    const key = try allocator.print("jsxProps{d}", .{handed_over});
    try js.global.set(key, props);
    return key;
}
