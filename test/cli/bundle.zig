const std = @import("std");
const Bundle = @import("zx").util.devtool.Bundle;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn section(out: *std.ArrayList(u8), id: u8, body: []const u8) !void {
    try out.appendSlice(gpa, &.{ id, @intCast(body.len) });
    try out.appendSlice(gpa, body);
}

// One imported function, then functions of the given body sizes and names.
fn wasm(functions: []const struct { []const u8, u8 }) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x00asm\x01\x00\x00\x00");
    try section(&out, 2, "\x01\x01e\x01f\x00\x00");

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.append(gpa, @intCast(functions.len));
    for (functions) |f| {
        try body.append(gpa, f[1]);
        try body.appendNTimes(gpa, 0x0b, f[1]);
    }
    try section(&out, 10, body.items);

    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    try names.append(gpa, @intCast(functions.len));
    for (functions, 1..) |f, i| {
        try names.appendSlice(gpa, &.{ @intCast(i), @intCast(f[0].len) });
        try names.appendSlice(gpa, f[0]);
    }
    body.clearRetainingCapacity();
    try body.appendSlice(gpa, "\x04name");
    try section(&body, 1, names.items);
    try section(&out, 0, body.items);
    return out.toOwnedSlice(gpa);
}

test "bundle > sizes by file and what changed" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bundle: Bundle = .{ .gpa = gpa };
    defer bundle.deinit();

    const first = try wasm(&.{
        .{ "pages.home.page.Counter", 10 },
        .{ "pages.home.page.Counter.render__func_7", 5 },
        .{ "Io.Writer.print__func_9", 7 },
        .{ "memcpy", 3 },
    });
    defer gpa.free(first);
    try bundle.add("assets/_/app.dev.wasm", first);
    // The same bytes again aren't a new build.
    try bundle.add("assets/_/app.dev.wasm", first);

    const file = (try bundle.toReport(arena)).files[0];
    try expectEqual(null, file.previous);
    try expectEqual(3, file.modules.len);
    try expectEqualStrings("pages.home.page", file.modules[0].name);
    try expectEqual(.app, file.modules[0].origin);
    try expectEqual(15, file.modules[0].size);
    try expectEqual(1, file.modules[0].items.len);
    try expectEqualStrings("Counter", file.modules[0].items[0].name);
    try expectEqualStrings("Io", file.modules[1].name);
    try expectEqual(.std, file.modules[1].origin);

    const second = try wasm(&.{
        .{ "pages.home.page.Counter", 10 },
        .{ "pages.home.page.Counter.render__func_8", 9 },
        .{ "pages.about.page.Map", 4 },
    });
    defer gpa.free(second);
    try bundle.add("assets/_/app.dev.wasm", second);
    const changed = (try bundle.toReport(arena)).files[0];
    try expectEqual(19, changed.modules[0].size);
    try expectEqual(15, changed.modules[0].previous.?);
    try expectEqual(0, changed.modules[1].previous.?);
    // Gone from the build, still listed.
    const gone = for (changed.modules) |m| {
        if (std.mem.eql(u8, m.name, "Io")) break m;
    } else return error.TestUnexpectedResult;
    try expectEqual(0, gone.size);
    try expectEqual(7, gone.previous.?);
}

test "bundle > rejects what isn't wasm" {
    var bundle: Bundle = .{ .gpa = gpa };
    defer bundle.deinit();
    const good = try wasm(&.{.{ "a.b", 4 }});
    defer gpa.free(good);
    try std.testing.expectError(error.InvalidWasm, bundle.add("x", "<html>"));
    for (9..good.len) |n| bundle.add("x", good[0..n]) catch {};
}
