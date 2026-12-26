const std = @import("std");
const testing = std.testing;
const lang = @import("lang");
const dwarf = lang.dwarf;

// As the line table's directory and name are joined, with the system's separators.
fn generatedPath(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    return std.Io.Dir.path.resolveAlloc(arena, &.{ "/cache", name });
}

// `return` is on line 2 of the .zx and on line 3 of the Zig, after the builder.
const zx = "fn a() void {\n    return (<p />);\n}\n";

fn section(arena: std.mem.Allocator, name: []const u8, data: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeByte(0);
    try out.writer.writeUleb128(1 + name.len + data.len);
    try out.writer.writeUleb128(name.len);
    try out.writer.writeAll(name);
    try out.writer.writeAll(data);
    return out.written();
}

fn unit(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(bytes.len), .little);
    return std.mem.concat(arena, u8, &.{ &length, bytes });
}

fn lineUnit(arena: std.mem.Allocator, file: []const u8, program: []const u8) ![]const u8 {
    const header = try std.mem.concat(arena, u8, &.{
        // One byte instructions, line base -5, line range 14, opcode base 13.
        &.{ 1, 1, 1, 0xfb, 14, 13, 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1 },
        "/cache\x00\x00",
        file,
        "\x00",
    });
    return unit(arena, try std.mem.concat(arena, u8, &.{ &.{ 4, 0, @intCast(header.len), 0, 0, 0 }, header, program }));
}

fn module(arena: std.mem.Allocator, line: []const u8, info: []const u8, abbrev: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{
        "\x00asm\x01\x00\x00\x00",
        try section(arena, ".debug_abbrev", abbrev),
        try section(arena, ".debug_info", info),
        try section(arena, ".debug_line", line),
    });
}

fn sources(arena: std.mem.Allocator) !dwarf.Sources {
    const result = (try lang.Ast.parse(arena, zx, .{ .path = "app/page.zx", .map = .inlined })).value;
    const zig = try std.mem.concat(arena, u8, &.{ result.zig_source, "\n", try result.sourcemap.?.formatEmbed(arena) });
    var list: dwarf.Sources = .empty;
    var source = (try dwarf.Source.parse(arena, zig)).?;
    try testing.expectEqualStrings("app/page.zx", source.path);
    source.path = "/app/page.zx";
    try list.put(arena, try generatedPath(arena, "app/page.zig"), source);
    return list;
}

// An advance of 1 with line +1 is a special opcode: 1 - -5 + 14 * 1 + 13.
const next_line = 33;
const end = [_]u8{ 0, 1, 1 };

test "dwarf > lines, calls and offsets point at the .zx" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    // Line 1, then the builder on line 2 and `return` on line 3.
    const first = try lineUnit(arena, "app/page.zig\x00\x01\x00\x00", &([_]u8{ 5, 1, 1, 5, 5, next_line, next_line } ++ end));
    const second = try lineUnit(arena, "other.zig\x00\x01\x00\x00", &([_]u8{ next_line, next_line } ++ end));

    // A unit with its line table, then an inlined call on line 3 of the Zig.
    const abbrev = [_]u8{ 1, 0x11, 1, 0x10, 0x17, 0, 0, 2, 0x1d, 0, 0x58, 0x0b, 0x59, 0x0b, 0x57, 0x0b, 0, 0, 0 };
    const info = [_]u8{ 4, 0, 0, 0, 0, 0, 4, 1 };
    const wasm = try module(
        arena,
        try std.mem.concat(arena, u8, &.{ first, second }),
        try std.mem.concat(arena, u8, &.{
            try unit(arena, &(info ++ [_]u8{ 0, 0, 0, 0, 2, 1, 3, 5, 0 })),
            try unit(arena, &(info ++ [_]u8{ @intCast(first.len), 0, 0, 0, 2, 1, 3, 5, 0 })),
        }),
        &abbrev,
    );

    const paths = try dwarf.filePaths(arena, wasm);
    try testing.expectEqual(2, paths.len);
    try testing.expectEqualStrings(try generatedPath(arena, "app/page.zig"), paths[0]);

    const list = try sources(arena);
    // The builder and `return` are both line 2: +1, then +0 with the same advance.
    const mapped_first = try lineUnit(arena, "/app/page.zx\x00\x00\x00\x00", &([_]u8{ 5, 1, 1, 5, 5, next_line, next_line - 1 } ++ end));
    const expected = try module(
        arena,
        try std.mem.concat(arena, u8, &.{ mapped_first, second }),
        try std.mem.concat(arena, u8, &.{
            try unit(arena, &(info ++ [_]u8{ 0, 0, 0, 0, 2, 1, 2, 5, 0 })),
            // Another file's lines stay.
            try unit(arena, &(info ++ [_]u8{ @intCast(mapped_first.len), 0, 0, 0, 2, 1, 3, 5, 0 })),
        }),
        &abbrev,
    );
    try testing.expectEqualSlices(u8, expected, try dwarf.remap(arena, wasm, &list));
}

test "dwarf > a copied file keeps its lines" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const program = [_]u8{ 5, 5, next_line, next_line } ++ end;
    const wasm = try module(arena, try lineUnit(arena, "app/util.zig\x00\x01\x00\x00", &program), "", "");
    var list: dwarf.Sources = .empty;
    try list.put(arena, try generatedPath(arena, "app/util.zig"), .{ .path = "/app/util.zig" });
    const expected = try module(arena, try lineUnit(arena, "/app/util.zig\x00\x00\x00\x00", &program), "", "");
    try testing.expectEqualSlices(u8, expected, try dwarf.remap(arena, wasm, &list));
}

test "dwarf > a wasm without debug info stays as it is" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const list = try sources(arena);
    const wasm = "\x00asm\x01\x00\x00\x00";
    try testing.expectEqual(0, (try dwarf.filePaths(arena, wasm)).len);
    try testing.expectEqualStrings(wasm, try dwarf.remap(arena, wasm, &list));
    try testing.expectError(error.InvalidWasm, dwarf.remap(arena, "nope", &list));
}

test "dwarf > lines map both ways, past copied whitespace" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const list = try sources(arena);
    const map = list.get(try generatedPath(arena, "app/page.zig")).?;
    try testing.expectEqual(1, map.toGeneratedLine(1));
    try testing.expectEqual(2, map.toSource(.{ .line = 3 }).line);
    const line = map.toGeneratedLine(2).?;
    try testing.expectEqual(2, map.toSource(.{ .line = line }).line);
    // Past the end there is no code.
    try testing.expectEqual(null, map.toGeneratedLine(100));
    // A copy has the same lines.
    const copy: lang.dwarf.Source = .{ .path = "/app/util.zig" };
    try testing.expectEqual(7, copy.toGeneratedLine(7));
    try testing.expectEqual(7, copy.toSource(.{ .line = 7, .column = 3 }).line);
}
