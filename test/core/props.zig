const std = @import("std");
const zx = @import("zx");

const testing = std.testing;
const props = zx.util.props;

const Props = struct {
    title: []const u8 = "default",
    count: i32 = 0,
};

test "coerce > fills defaults for missing fields" {
    const coerced = props.coerce(Props, .{ .title = "hi" });
    try testing.expectEqualStrings("hi", coerced.title);
    try testing.expectEqual(@as(i32, 0), coerced.count);
}

test "coerce > keeps provided fields" {
    const coerced = props.coerce(Props, .{ .title = "x", .count = 7 });
    try testing.expectEqualStrings("x", coerced.title);
    try testing.expectEqual(@as(i32, 7), coerced.count);
}

test "zxon > serializes positional values" {
    const encoded = props.zxon(testing.allocator, props.coerce(Props, .{ .title = "Main", .count = 5 })).?;
    defer testing.allocator.free(encoded);
    try testing.expectEqualStrings("[\"Main\",5]", encoded);
}

test "zxon > applies defaults before serialize" {
    const encoded = props.zxon(testing.allocator, props.coerce(Props, .{ .count = 3 })).?;
    defer testing.allocator.free(encoded);
    try testing.expectEqualStrings("[\"default\",3]", encoded);
}

test "zxon > empty struct returns null" {
    const Empty = struct {};
    try testing.expect(props.zxon(testing.allocator, Empty{}) == null);
}

test "merged > override wins and adds new fields" {
    const Base = struct { a: i32 = 1, b: []const u8 = "b" };
    const Override = struct { b: []const u8 = "B", c: bool = true };
    const M = props.Merged(Base, Override);

    try testing.expect(@hasField(M, "a"));
    try testing.expect(@hasField(M, "b"));
    try testing.expect(@hasField(M, "c"));
    try testing.expect(@FieldType(M, "b") == []const u8);
    try testing.expect(@FieldType(M, "c") == bool);
}

test "isComptime > literal props are comptime" {
    try testing.expect(props.isComptime(@TypeOf(.{ .title = "x", .count = 7 })));
    try testing.expect(props.isComptime(@TypeOf(.{})));
}

test "isComptime > names the first runtime prop" {
    var count: i32 = 7;
    _ = &count;
    try testing.expect(!props.isComptime(@TypeOf(.{ .title = "x", .count = count })));
    try testing.expectEqualStrings("count", props.runtimeField(@TypeOf(.{ .title = "x", .count = count })).?);
}

test "comptimeValue > rebuilds the literal from its type" {
    const T = @TypeOf(.{ .title = "x", .count = 7 });
    const coerced = comptime props.coerce(Props, props.comptimeValue(T));
    try testing.expectEqualStrings("x", coerced.title);
    try testing.expectEqual(@as(i32, 7), coerced.count);
}

test "comptimeKey > formats the key field" {
    try testing.expectEqual(null, props.comptimeKey(.{ .title = "x" }));
    try testing.expectEqualStrings("42", props.comptimeKey(.{ .key = 42 }).?);
}

test "zxon > a handler among the props leaves the others" {
    const Handled = struct { title: []const u8, onsubmit: ?zx.EventHandler = null, count: i32 = 0 };
    const text = props.zxon(testing.allocator, Handled{ .title = "x", .count = 7 }).?;
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("[\"x\",null,7]", text);

    const read = try zx.util.zxon.parse(Handled, testing.allocator, text, .{});
    defer testing.allocator.free(read.title);
    try testing.expectEqualStrings("x", read.title);
    try testing.expectEqual(null, read.onsubmit);
    try testing.expectEqual(7, read.count);
}
