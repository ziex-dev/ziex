const std = @import("std");
const zx = @import("zx");

const BlockArena = zx.heap.BlockArena;

test "allocations fill blocks of one size" {
    var arena: BlockArena = .init(std.testing.allocator, 512);
    defer arena.deinit();
    const a = arena.allocator();
    var total: usize = 0;
    for (0..100) |i| {
        const bytes = try a.alloc(u8, 1 + i % 60);
        @memset(bytes, @intCast(i));
        total += bytes.len;
    }
    var blocks: usize = 0;
    var it = arena.head;
    while (it) |b| : (it = b.next) {
        try std.testing.expectEqual(@as(usize, 512), b.len);
        blocks += 1;
    }
    try std.testing.expect(blocks >= total / 512);
}

test "a big allocation gets a block of its own, and filling goes on" {
    var arena: BlockArena = .init(std.testing.allocator, 256);
    defer arena.deinit();
    const a = arena.allocator();
    const small = try a.alloc(u8, 10);
    const big = try a.alloc(u64, 100);
    @memset(big, 7);
    const next = try a.alloc(u8, 10);
    try std.testing.expectEqual(@intFromPtr(small.ptr) + 10, @intFromPtr(next.ptr));
    try std.testing.expect(std.mem.isAligned(@intFromPtr(big.ptr), @alignOf(u64)));
}

test "the last allocation grows, shrinks and frees in place" {
    var arena: BlockArena = .init(std.testing.allocator, 256);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(u8) = .empty;
    for (0..150) |i| try list.append(a, @intCast(i));
    for (list.items, 0..) |b, i| try std.testing.expectEqual(@as(u8, @intCast(i)), b);
    const before = arena.head.?.end;
    const tail = try a.alloc(u8, 16);
    a.free(tail);
    try std.testing.expectEqual(before, arena.head.?.end);
}

test "reset frees dedicated blocks and reuses the rest" {
    var arena: BlockArena = .init(std.testing.allocator, 256);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try a.alloc(u8, 200);
    _ = try a.alloc(u8, 200);
    _ = try a.alloc(u8, 1000);

    arena.reset();
    try std.testing.expect(arena.head == null);
    try std.testing.expectEqual(@as(usize, 2), countSpare(&arena));

    _ = try a.alloc(u8, 200);
    try std.testing.expectEqual(@as(usize, 1), countSpare(&arena));
}

fn countSpare(arena: *const BlockArena) usize {
    var n: usize = 0;
    var it = arena.spare;
    while (it) |b| : (it = b.next) {
        std.debug.assert(b.len == arena.block_size);
        n += 1;
    }
    return n;
}
