const std = @import("std");
const zx = @import("zx");

const testing = std.testing;
const VTree = zx.util.vdom.VTree;
const VNode = zx.util.vdom.VNode;
const Patch = zx.util.vdom.Patch;

test "same" {
    const allocator = testing.allocator;

    const comp1 = zx.Component{ .element = .{ .tag = .div } };
    const comp2 = zx.Component{ .element = .{ .tag = .div } };

    var tree = try VTree.init(allocator, comp1);
    defer tree.deinit(allocator);

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), comp2);

    try testing.expectEqual(@as(usize, 0), patches.len);
}

test "replace tag" {
    const allocator = testing.allocator;

    const child1 = zx.Component{ .element = .{ .tag = .div } };
    const comp1 = zx.Component{ .element = .{ .tag = .div, .children = &[_]zx.Component{child1} } };

    const child2 = zx.Component{ .element = .{ .tag = .span } };
    const comp2 = zx.Component{ .element = .{ .tag = .div, .children = &[_]zx.Component{child2} } };

    var tree = try VTree.init(allocator, comp1);
    defer tree.deinit(allocator);

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), comp2);

    try testing.expectEqual(@as(usize, 1), patches.len);
    try testing.expectEqual(.replace, std.meta.activeTag(patches[0]));

    if (patches.len > 0) {
        patches[0].replace.new_vnode.deinit(allocator);
    }
}

test "root replace" {
    const allocator = testing.allocator;

    const comp1 = zx.Component{ .element = .{ .tag = .div } };
    const comp2 = zx.Component{ .element = .{ .tag = .span } };

    var tree = try VTree.init(allocator, comp1);
    defer tree.deinit(allocator);

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), comp2);

    // Parent is null for root, so no REPLACE patch is appended.
    try testing.expectEqual(@as(usize, 0), patches.len);
}

test "text update" {
    const allocator = testing.allocator;

    const child1 = zx.Component{ .text = "Hello" };
    const comp1 = zx.Component{ .element = .{ .tag = .div, .children = &[_]zx.Component{child1} } };

    const child2 = zx.Component{ .text = "World" };
    const comp2 = zx.Component{ .element = .{ .tag = .div, .children = &[_]zx.Component{child2} } };

    var tree = try VTree.init(allocator, comp1);
    defer tree.deinit(allocator);

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), comp2);

    try testing.expectEqual(@as(usize, 1), patches.len);
    try testing.expectEqual(.text, std.meta.activeTag(patches[0]));
    try testing.expectEqualStrings("World", patches[0].text.new_text);
}

test "attributes update" {
    const allocator = testing.allocator;

    const attr1 = zx.Element.Attribute{ .name = "id", .value = "app" };
    const comp1 = zx.Component{ .element = .{ .tag = .div, .attributes = &[_]zx.Element.Attribute{attr1} } };

    const attr2_1 = zx.Element.Attribute{ .name = "id", .value = "app2" };
    const attr2_2 = zx.Element.Attribute{ .name = "class", .value = "container" };
    const comp2 = zx.Component{ .element = .{ .tag = .div, .attributes = &[_]zx.Element.Attribute{ attr2_1, attr2_2 } } };

    var tree = try VTree.init(allocator, comp1);
    defer tree.deinit(allocator);

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), comp2);

    try testing.expectEqual(@as(usize, 1), patches.len);
    try testing.expectEqual(.update, std.meta.activeTag(patches[0]));

    const update_data = patches[0].update;

    try testing.expectEqual(@as(usize, 2), update_data.attributes.len);
    try testing.expectEqualStrings("app2", attrValue(update_data.attributes, "id").?);
    try testing.expectEqualStrings("container", attrValue(update_data.attributes, "class").?);
}

test "remove attr" {
    const allocator = testing.allocator;

    const attr1 = zx.Element.Attribute{ .name = "class", .value = "btn" };
    const comp1 = zx.Component{ .element = .{ .tag = .div, .attributes = &[_]zx.Element.Attribute{attr1} } };

    const comp2 = zx.Component{ .element = .{ .tag = .div, .attributes = null } };

    var tree = try VTree.init(allocator, comp1);
    defer tree.deinit(allocator);

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), comp2);

    try testing.expectEqual(@as(usize, 1), patches.len);
    try testing.expectEqual(.update, std.meta.activeTag(patches[0]));

    const update_data = patches[0].update;

    try testing.expectEqual(@as(usize, 0), update_data.attributes.len);
    try testing.expectEqual(@as(usize, 1), update_data.removed_attributes.len);
    try testing.expectEqualStrings("class", update_data.removed_attributes[0]);
}

test "placement" {
    const allocator = testing.allocator;

    const comp1 = zx.Component{ .element = .{ .tag = .div, .children = null } };

    const child2 = zx.Component{ .element = .{ .tag = .span } };
    const comp2 = zx.Component{ .element = .{ .tag = .div, .children = &[_]zx.Component{child2} } };

    var tree = try VTree.init(allocator, comp1);
    defer tree.deinit(allocator);

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), comp2);

    try testing.expectEqual(@as(usize, 1), patches.len);
    try testing.expectEqual(.placement, std.meta.activeTag(patches[0]));

    if (patches.len > 0) {
        patches[0].placement.vnode.deinit(allocator);
    }
}

test "deletion" {
    const allocator = testing.allocator;

    const child1 = zx.Component{ .element = .{ .tag = .span } };
    const comp1 = zx.Component{ .element = .{ .tag = .div, .children = &[_]zx.Component{child1} } };

    const comp2 = zx.Component{ .element = .{ .tag = .div, .children = null } };

    var tree = try VTree.init(allocator, comp1);
    defer tree.deinit(allocator);

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), comp2);

    // Removing every child of an element is a single clear.
    try testing.expectEqual(@as(usize, 1), patches.len);
    try testing.expectEqual(.clear, std.meta.activeTag(patches[0]));
}

fn keyedList(comptime keys: []const []const u8) zx.Component {
    const items = comptime blk: {
        var items: [keys.len]zx.Component = undefined;
        for (keys, &items) |key, *item| {
            item.* = .{ .element = .{ .tag = .li, .attributes = &[_]zx.Element.Attribute{.{ .name = "key", .value = key }} } };
        }
        const final = items;
        break :blk final;
    };
    return .{ .element = .{ .tag = .ul, .children = &items } };
}

fn countPatches(patches: []const Patch, tag: zx.util.vdom.PatchType) usize {
    var n: usize = 0;
    for (patches) |patch| n += @intFromBool(patch == tag);
    return n;
}

fn attrValue(attrs: []const Patch.Attr, name: []const u8) ?[]const u8 {
    for (attrs) |attr| if (std.mem.eql(u8, attr.name, name)) return attr.value;
    return null;
}

test "keyed swap moves only the swapped rows" {
    const allocator = testing.allocator;

    var tree = try VTree.init(allocator, keyedList(&.{ "a", "b", "c", "d", "e", "f" }));
    defer tree.deinit(allocator);
    const b_id = tree.vtree.children.items[1].id;
    const e_id = tree.vtree.children.items[4].id;

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), keyedList(&.{ "a", "e", "c", "d", "b", "f" }));

    try testing.expectEqual(@as(usize, 2), patches.len);
    try testing.expectEqual(@as(usize, 2), countPatches(patches, .move));
    for (patches) |patch| {
        const id = patch.move.vnode_id;
        try testing.expect(id == b_id or id == e_id);
    }
}

test "keyed move to end references no sibling" {
    const allocator = testing.allocator;

    var tree = try VTree.init(allocator, keyedList(&.{ "a", "b", "c" }));
    defer tree.deinit(allocator);
    const a_id = tree.vtree.children.items[0].id;

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), keyedList(&.{ "b", "c", "a" }));

    try testing.expectEqual(@as(usize, 1), patches.len);
    const move = patches[0].move;
    try testing.expectEqual(a_id, move.vnode_id);
    try testing.expectEqual(@as(?u64, null), move.reference_id);
}

test "keyed prepend places before the old first row" {
    const allocator = testing.allocator;

    var tree = try VTree.init(allocator, keyedList(&.{ "a", "b" }));
    defer tree.deinit(allocator);
    const a_id = tree.vtree.children.items[0].id;

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), keyedList(&.{ "x", "y", "a", "b" }));
    defer {
        for (patches) |patch| if (patch == .placement) patch.placement.vnode.deinit(allocator);
    }

    // Back to front: y goes before a, then x before y.
    try testing.expectEqual(@as(usize, 2), patches.len);
    const y = patches[0].placement;
    const x = patches[1].placement;
    try testing.expectEqual(@as(?u64, a_id), y.reference_id);
    try testing.expectEqual(@as(?u64, y.vnode.id), x.reference_id);
}

test "conditional fragment preserves sibling vnodes" {
    const allocator = testing.allocator;

    const empty_frag = zx.Component{ .element = .{ .tag = .fragment, .children = null } };
    const welcome_p = zx.Component{ .element = .{ .tag = .p, .children = &[_]zx.Component{.{ .text = "Welcome" }} } };
    const msg_p = zx.Component{ .element = .{ .tag = .p, .children = &[_]zx.Component{.{ .text = "msg" }} } };
    const input_name = zx.Component{ .element = .{ .tag = .input, .attributes = &[_]zx.Element.Attribute{.{ .name = "name", .value = "name" }} } };
    const input_id = zx.Component{ .element = .{ .tag = .input, .attributes = &[_]zx.Element.Attribute{.{ .name = "name", .value = "id" }} } };

    const comp1 = zx.Component{ .element = .{ .tag = .form, .children = &[_]zx.Component{ empty_frag, msg_p, input_name, input_id } } };

    const cond_frag = zx.Component{ .element = .{ .tag = .fragment, .children = &[_]zx.Component{welcome_p} } };
    const comp2 = zx.Component{ .element = .{ .tag = .form, .children = &[_]zx.Component{ cond_frag, msg_p, input_name, input_id } } };

    var tree = try VTree.init(allocator, comp1);
    defer tree.deinit(allocator);

    const input_name_id = tree.vtree.children.items[2].id;
    const input_id_id = tree.vtree.children.items[3].id;

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), comp2);
    defer {
        for (patches) |patch| {
            if (patch == .replace) {
                patch.replace.new_vnode.deinit(allocator);
            }
            if (patch == .placement) {
                patch.placement.vnode.deinit(allocator);
            }
        }
    }

    // Sibling inputs must not be replaced when a conditional fragment gains content.
    for (patches) |patch| {
        if (patch == .replace) {
            try testing.expect(patch.replace.old_vnode_id != input_name_id);
            try testing.expect(patch.replace.old_vnode_id != input_id_id);
        }
    }

    try testing.expectEqual(input_name_id, tree.vtree.children.items[2].id);
    try testing.expectEqual(input_id_id, tree.vtree.children.items[3].id);
}

test "for-loop fragment clears all keyed children" {
    const allocator = testing.allocator;

    const item1 = zx.Component{ .element = .{ .tag = .li, .attributes = &[_]zx.Element.Attribute{.{ .name = "key", .value = "1" }}, .children = &[_]zx.Component{.{ .text = "a" }} } };
    const item2 = zx.Component{ .element = .{ .tag = .li, .attributes = &[_]zx.Element.Attribute{.{ .name = "key", .value = "2" }}, .children = &[_]zx.Component{.{ .text = "b" }} } };
    const item3 = zx.Component{ .element = .{ .tag = .li, .attributes = &[_]zx.Element.Attribute{.{ .name = "key", .value = "3" }}, .children = &[_]zx.Component{.{ .text = "c" }} } };

    const list_frag = zx.Component{ .element = .{ .tag = .fragment, .children = &[_]zx.Component{ item1, item2, item3 } } };
    const empty_frag = zx.Component{ .element = .{ .tag = .fragment, .children = null } };

    const comp1 = zx.Component{ .element = .{ .tag = .ul, .children = &[_]zx.Component{list_frag} } };
    const comp2 = zx.Component{ .element = .{ .tag = .ul, .children = &[_]zx.Component{empty_frag} } };

    var tree = try VTree.init(allocator, comp1);
    defer tree.deinit(allocator);

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), comp2);

    try testing.expectEqual(@as(usize, 1), patches.len);
    try testing.expectEqual(.clear, std.meta.activeTag(patches[0]));
    try testing.expectEqual(tree.vtree.children.items[0].id, patches[0].clear.vnode_id);
}

test "conditional fragment placement into empty slot" {
    const allocator = testing.allocator;

    const empty_frag = zx.Component{ .element = .{ .tag = .fragment, .children = null } };
    const welcome_p = zx.Component{ .element = .{ .tag = .p, .children = &[_]zx.Component{.{ .text = "Welcome" }} } };
    const msg_p = zx.Component{ .element = .{ .tag = .p, .children = &[_]zx.Component{.{ .text = "msg" }} } };

    const comp1 = zx.Component{ .element = .{ .tag = .form, .children = &[_]zx.Component{ empty_frag, msg_p } } };

    const cond_frag = zx.Component{ .element = .{ .tag = .fragment, .children = &[_]zx.Component{welcome_p} } };
    const comp2 = zx.Component{ .element = .{ .tag = .form, .children = &[_]zx.Component{ cond_frag, msg_p } } };

    var tree = try VTree.init(allocator, comp1);
    defer tree.deinit(allocator);

    const fragment_id = tree.vtree.children.items[0].id;

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), comp2);
    defer {
        for (patches) |patch| {
            if (patch == .placement) patch.placement.vnode.deinit(allocator);
        }
    }

    try testing.expectEqual(@as(usize, 1), patches.len);
    try testing.expectEqual(.placement, std.meta.activeTag(patches[0]));
    try testing.expectEqual(fragment_id, patches[0].placement.parent_id);
    try testing.expectEqual(@as(usize, 0), patches[0].placement.index);
}

test "if-without-else fragment to element uses placement not replace" {
    const allocator = testing.allocator;

    const empty_frag = zx.Component{ .element = .{ .tag = .fragment, .children = null } };
    const welcome_p = zx.Component{ .element = .{ .tag = .p, .children = &[_]zx.Component{
        .{ .text = "Welcome back, " },
        .{ .text = "Alice" },
        .{ .text = "!" },
    } } };
    const msg_p = zx.Component{ .element = .{ .tag = .p, .children = &[_]zx.Component{.{ .text = "Please log in." }} } };
    const input_name = zx.Component{ .element = .{ .tag = .input, .attributes = &[_]zx.Element.Attribute{.{ .name = "name", .value = "name" }} } };

    const comp1 = zx.Component{ .element = .{ .tag = .form, .children = &[_]zx.Component{ empty_frag, msg_p, input_name } } };
    const comp2 = zx.Component{ .element = .{ .tag = .form, .children = &[_]zx.Component{ welcome_p, msg_p, input_name } } };

    var tree = try VTree.init(allocator, comp1);
    defer tree.deinit(allocator);

    const fragment_id = tree.vtree.children.items[0].id;
    const msg_p_id = tree.vtree.children.items[1].id;

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), comp2);
    defer {
        for (patches) |patch| {
            switch (patch) {
                .placement => patch.placement.vnode.deinit(allocator),
                .replace => patch.replace.new_vnode.deinit(allocator),
                else => {},
            }
        }
    }

    for (patches) |patch| {
        try testing.expect(patch != .replace);
    }

    var saw_deletion = false;
    var saw_placement = false;
    for (patches) |patch| {
        if (patch == .deletion and patch.deletion.vnode_id == fragment_id) saw_deletion = true;
        if (patch == .placement and patch.placement.index == 0) saw_placement = true;
    }
    try testing.expect(saw_deletion);
    try testing.expect(saw_placement);
    try testing.expectEqual(msg_p_id, tree.vtree.children.items[1].id);
}

test "keyed list prepend places new item without index-shifting reuse" {
    const allocator = testing.allocator;

    const a = zx.Component{ .element = .{ .tag = .li, .attributes = &[_]zx.Element.Attribute{.{ .name = "key", .value = "a" }}, .children = &[_]zx.Component{.{ .text = "A" }} } };
    const b = zx.Component{ .element = .{ .tag = .li, .attributes = &[_]zx.Element.Attribute{.{ .name = "key", .value = "b" }}, .children = &[_]zx.Component{.{ .text = "B" }} } };
    const d = zx.Component{ .element = .{ .tag = .li, .attributes = &[_]zx.Element.Attribute{.{ .name = "key", .value = "d" }}, .children = &[_]zx.Component{.{ .text = "D" }} } };

    const list1 = zx.Component{ .element = .{ .tag = .ul, .children = &[_]zx.Component{ a, b } } };
    const list2 = zx.Component{ .element = .{ .tag = .ul, .children = &[_]zx.Component{ d, a, b } } };

    var tree = try VTree.init(allocator, list1);
    defer tree.deinit(allocator);

    const a_id = tree.vtree.children.items[0].id;
    const b_id = tree.vtree.children.items[1].id;

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), list2);
    defer {
        for (patches) |patch| {
            if (patch == .placement) patch.placement.vnode.deinit(allocator);
        }
    }

    var placements: usize = 0;
    var placed_key: ?[]const u8 = null;
    for (patches) |patch| {
        try testing.expect(patch != .replace);
        try testing.expect(patch != .deletion);
        if (patch == .placement) {
            placements += 1;
            placed_key = patch.placement.vnode.key;
            try testing.expectEqual(@as(usize, 0), patch.placement.index);
        }
    }
    try testing.expectEqual(@as(usize, 1), placements);
    try testing.expectEqualStrings("d", placed_key.?);
    // Existing keyed nodes keep their DOM identity; patches only place `d`.
    try testing.expectEqual(a_id, tree.vtree.children.items[0].id);
    try testing.expectEqual(b_id, tree.vtree.children.items[1].id);
}

test "keyed function component children preserve keys through resolve" {
    const allocator = testing.allocator;

    const Row = struct {
        fn call(_: ?*const anyopaque, _: std.mem.Allocator, _: ?[]const u8, _: ?*zx.Component.Fn.Section, _: ?std.Io) anyerror!zx.Component {
            return .{ .element = .{ .tag = .tr, .children = &[_]zx.Component{.{ .text = "row" }} } };
        }
        fn destroy(_: ?*const anyopaque, _: std.mem.Allocator) void {}
        const vtable: zx.Component.Fn.VTable = .{ .call = call, .destroy = destroy };
    };

    const row_a = zx.Component{ .@"fn" = &.{
        .vtable = &Row.vtable,
        .data = null,
        .allocator = allocator,
        .name = "Row",
        .key = "a",
        .id = .undef,
    } };
    const row_b = zx.Component{ .@"fn" = &.{
        .vtable = &Row.vtable,
        .data = null,
        .allocator = allocator,
        .name = "Row",
        .key = "b",
        .id = .undef,
    } };
    const row_d = zx.Component{ .@"fn" = &.{
        .vtable = &Row.vtable,
        .data = null,
        .allocator = allocator,
        .name = "Row",
        .key = "d",
        .id = .undef,
    } };

    const tbody1 = zx.Component{ .element = .{ .tag = .tbody, .children = &[_]zx.Component{ row_a, row_b } } };
    const tbody2 = zx.Component{ .element = .{ .tag = .tbody, .children = &[_]zx.Component{ row_d, row_a, row_b } } };

    var tree = try VTree.init(allocator, tbody1);
    defer tree.deinit(allocator);

    try testing.expectEqualStrings("a", tree.vtree.children.items[0].key.?);
    try testing.expectEqualStrings("b", tree.vtree.children.items[1].key.?);
    const a_id = tree.vtree.children.items[0].id;
    const b_id = tree.vtree.children.items[1].id;

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), tbody2);
    defer {
        for (patches) |patch| {
            if (patch == .placement) patch.placement.vnode.deinit(allocator);
        }
    }

    var placements: usize = 0;
    for (patches) |patch| {
        try testing.expect(patch != .replace);
        try testing.expect(patch != .deletion);
        if (patch == .placement) {
            placements += 1;
            try testing.expectEqualStrings("d", patch.placement.vnode.key.?);
            try testing.expectEqual(@as(usize, 0), patch.placement.index);
        }
    }
    try testing.expectEqual(@as(usize, 1), placements);
    // Reused component rows keep the same vnode ids (handlers stay on the right rows).
    try testing.expectEqual(a_id, tree.vtree.children.items[0].id);
    try testing.expectEqual(b_id, tree.vtree.children.items[1].id);
}

test "update > a root that is another component keeps its nodes" {
    const allocator = testing.allocator;

    const Root = struct {
        fn call(data: ?*const anyopaque, _: std.mem.Allocator, _: ?[]const u8, _: ?*zx.Component.Fn.Section, _: ?std.Io) anyerror!zx.Component {
            const text: *const []const u8 = @ptrCast(@alignCast(data.?));
            if (text.len == 0) return .{ .element = .{ .tag = .span } };
            return .{ .element = .{ .tag = .div, .attributes = &title } };
        }
        const title = [_]zx.Element.Attribute{.{ .name = "title", .value = "same" }};
        fn destroy(_: ?*const anyopaque, _: std.mem.Allocator) void {}
        const vtable: zx.Component.Fn.VTable = .{ .call = call, .destroy = destroy };

        fn of(text: *const []const u8) zx.Component.Fn {
            return .{ .vtable = &vtable, .data = @ptrCast(text), .allocator = testing.allocator, .name = "Root", .id = .undef };
        }
    };
    const div: []const u8 = "div";
    const none: []const u8 = "";
    const root = Root.of(&div);
    const other = Root.of(&none);

    var tree = try VTree.init(allocator, .{ .@"fn" = &root });
    defer tree.deinit(allocator);
    const id = tree.vtree.id;

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = (try tree.update(allocator, scratch.allocator(), .{ .@"fn" = &root })).?;
    try testing.expectEqual(0, patches.len);
    try testing.expectEqual(id, tree.vtree.id);
    try testing.expectEqual(null, try tree.update(allocator, scratch.allocator(), .{ .@"fn" = &other }));
}

test "if before for list resolves insert reference to first list item" {
    const allocator = testing.allocator;

    const title = zx.Component{ .element = .{ .tag = .h2, .children = &[_]zx.Component{.{ .text = "Title" }} } };
    const empty_frag = zx.Component{ .element = .{ .tag = .fragment, .children = null } };
    const new_p = zx.Component{ .element = .{ .tag = .p, .children = &[_]zx.Component{.{ .text = "New" }} } };
    const list = zx.Component{ .element = .{ .tag = .fragment, .children = &[_]zx.Component{
        .{ .element = .{ .tag = .p, .children = &[_]zx.Component{.{ .text = "B" }} } },
        .{ .element = .{ .tag = .p, .children = &[_]zx.Component{.{ .text = "A" }} } },
    } } };

    const before = zx.Component{ .element = .{ .tag = .div, .children = &[_]zx.Component{ title, empty_frag, list } } };
    const after = zx.Component{ .element = .{ .tag = .div, .children = &[_]zx.Component{ title, new_p, list } } };

    var tree = try VTree.init(allocator, before);
    defer tree.deinit(allocator);

    const fragment_id = tree.vtree.children.items[1].id;
    const first_item_id = tree.vtree.children.items[2].children.items[0].id;

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), after);
    defer {
        for (patches) |patch| {
            if (patch == .placement) patch.placement.vnode.deinit(allocator);
        }
    }

    var placement_index: ?usize = null;
    var saw_deletion = false;
    for (patches) |patch| {
        if (patch == .deletion and patch.deletion.vnode_id == fragment_id) saw_deletion = true;
        if (patch == .placement) placement_index = patch.placement.index;
    }
    try testing.expect(saw_deletion);
    try testing.expectEqual(@as(?usize, 1), placement_index);

    // The client applies DELETION first, leaving [title, list]. The node placed at
    // index 1 must go before the list's first item, not be appended at the end.
    const remaining = [_]*VNode{ tree.vtree.children.items[0], tree.vtree.children.items[2] };
    try testing.expectEqual(@as(?u64, first_item_id), zx.util.vdom.firstDomNodeIdFrom(remaining[placement_index.?..]));
}

test "first dom node skips empty fragments" {
    const allocator = testing.allocator;

    const empty_frag = zx.Component{ .element = .{ .tag = .fragment, .children = null } };
    const button = zx.Component{ .element = .{ .tag = .button, .children = &[_]zx.Component{.{ .text = "Add" }} } };
    const root = zx.Component{ .element = .{ .tag = .div, .children = &[_]zx.Component{ empty_frag, empty_frag, button } } };

    var tree = try VTree.init(allocator, root);
    defer tree.deinit(allocator);

    const children = tree.vtree.children.items;
    try testing.expectEqual(@as(?u64, children[2].id), zx.util.vdom.firstDomNodeIdFrom(children));
    try testing.expectEqual(@as(?u64, null), zx.util.vdom.firstDomNodeIdFrom(children[0..2]));
    try testing.expectEqual(@as(?u64, null), zx.util.vdom.firstDomNodeIdFrom(children[3..]));
}

test "first dom node descends into nested fragments" {
    const allocator = testing.allocator;

    const nested = zx.Component{ .element = .{ .tag = .fragment, .children = &[_]zx.Component{
        .{ .element = .{ .tag = .fragment, .children = null } },
        .{ .element = .{ .tag = .fragment, .children = &[_]zx.Component{.{ .text = "deep" }} } },
    } } };
    const root = zx.Component{ .element = .{ .tag = .div, .children = &[_]zx.Component{nested} } };

    var tree = try VTree.init(allocator, root);
    defer tree.deinit(allocator);

    const outer = tree.vtree.children.items[0];
    const text_id = outer.children.items[1].children.items[0].id;
    try testing.expectEqual(@as(?u64, text_id), zx.util.vdom.firstDomNodeId(outer));
}

test "domNodeAfter: stops at the enclosing element" {
    const allocator = testing.allocator;

    // <div>{for}<div>{for}{if}</div>{/for}{if}<p/></div>: an insert into the
    // inner `{if}` must append to the inner <div>, not land before the outer <p>.
    const empty_if = zx.Component{ .element = .{ .tag = .fragment } };
    const inner_for = zx.Component{ .element = .{ .tag = .fragment, .children = &.{empty_if} } };
    const column = zx.Component{ .element = .{ .tag = .div, .children = &.{inner_for} } };
    const outer_for = zx.Component{ .element = .{ .tag = .fragment, .children = &.{column} } };
    const trailing = zx.Component{ .element = .{ .tag = .p } };
    const root = zx.Component{ .element = .{ .tag = .div, .children = &.{ outer_for, trailing } } };

    var tree = try VTree.init(allocator, root);
    defer tree.deinit(allocator);

    const column_vnode = tree.vtree.children.items[0].children.items[0];
    const if_vnode = column_vnode.children.items[0].children.items[0];
    try testing.expectEqual(zx.util.vdom.After.append, zx.util.vdom.domNodeAfter(tree.vtree, if_vnode.id).?);

    // Climbing out of a fragment within the same element finds the next sibling.
    const outer_for_vnode = tree.vtree.children.items[0];
    const trailing_vnode = tree.vtree.children.items[1];
    try testing.expectEqual(zx.util.vdom.After{ .before = trailing_vnode.id }, zx.util.vdom.domNodeAfter(tree.vtree, outer_for_vnode.id).?);
}

fn StaticList(comptime items: []const []const u8) zx.Component {
    var _zx = zx.x.init(.{});
    var rows: [items.len]zx.Component = undefined;
    for (items, &rows) |item, *row| row.* = _zx.ele(.li, .{ .children = _zx.chs(.{_zx.txt(item)}) });
    return _zx.ele(.ul, .{ .children = &rows });
}

test "static subtrees > the same tree diffs to nothing, a different one still patches" {
    const allocator = testing.allocator;
    const a = comptime StaticList(&.{ "a", "b" });
    const b = comptime StaticList(&.{ "a", "c" });
    try testing.expect(a.element.static);

    var tree = try VTree.init(allocator, a);
    defer tree.deinit(allocator);
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();

    try testing.expectEqual(0, (try tree.diffWithComponent(allocator, scratch.allocator(), a)).len);
    const patches = try tree.diffWithComponent(allocator, scratch.allocator(), b);
    try testing.expectEqual(1, patches.len);
    try testing.expectEqualStrings("c", patches[0].text.new_text);
}
