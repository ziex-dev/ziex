/// Arena of same-size blocks; a larger allocation gets its own. Unlike
/// `std.heap.ArenaAllocator`, blocks never grow, so they fit a fragmented heap, and
/// `reset` reuses them instead of merging into one bigger buffer. Not thread-safe.
const BlockArena = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

child: Allocator,
block_size: usize,
// The block being filled, then full and dedicated ones.
head: ?*Block = null,
spare: ?*Block = null,

const Block = struct {
    next: ?*Block,
    len: usize,
    end: usize,

    fn bytes(b: *Block) []u8 {
        return (@as([*]u8, @ptrCast(b)) + @sizeOf(Block))[0 .. b.len - @sizeOf(Block)];
    }
};

pub fn init(child: Allocator, block_size: usize) BlockArena {
    return .{ .child = child, .block_size = @max(block_size, 256) };
}

pub fn deinit(self: *BlockArena) void {
    inline for (.{ self.head, self.spare }) |first| {
        var it = first;
        while (it) |b| {
            it = b.next;
            self.destroy(b);
        }
    }
    self.* = .init(self.child, self.block_size);
}

pub fn reset(self: *BlockArena) void {
    var it = self.head;
    while (it) |b| {
        it = b.next;
        if (b.len > self.block_size) {
            self.destroy(b);
        } else {
            b.next = self.spare;
            self.spare = b;
        }
    }
    self.head = null;
}

fn destroy(self: *BlockArena, b: *Block) void {
    self.child.rawFree(@as([*]u8, @ptrCast(b))[0..b.len], .of(Block), @returnAddress());
}

pub fn allocator(self: *BlockArena) Allocator {
    return .{ .ptr = self, .vtable = &.{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    } };
}

fn place(b: *Block, n: usize, alignment: Alignment) ?[*]u8 {
    const data = b.bytes();
    const start = alignment.forward(@intFromPtr(data.ptr) + b.end) - @intFromPtr(data.ptr);
    if (start + n > data.len) return null;
    b.end = start + n;
    return data.ptr + start;
}

fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
    const self: *BlockArena = @ptrCast(@alignCast(ctx));
    if (self.head) |head| if (place(head, n, alignment)) |ptr| return ptr;

    const needed = @sizeOf(Block) + alignment.toByteUnits() + n;
    const dedicated = needed > self.block_size;
    const b: *Block = if (!dedicated and self.spare != null) b: {
        const spare = self.spare.?;
        self.spare = spare.next;
        break :b spare;
    } else b: {
        const len = if (dedicated) needed else self.block_size;
        const fresh: *Block = @ptrCast(@alignCast(self.child.rawAlloc(len, .of(Block), ret_addr) orelse return null));
        fresh.len = len;
        break :b fresh;
    };
    b.end = 0;
    const ptr = place(b, n, alignment).?;
    // A dedicated block is full: keep filling the current one.
    if (dedicated and self.head != null) {
        b.next = self.head.?.next;
        self.head.?.next = b;
    } else {
        b.next = self.head;
        self.head = b;
    }
    return ptr;
}

// Whether `memory` is the last allocation in the block being filled.
fn isLast(self: *BlockArena, memory: []u8) bool {
    const head = self.head orelse return false;
    const data = head.bytes();
    return @intFromPtr(memory.ptr) + memory.len == @intFromPtr(data.ptr) + head.end;
}

fn resize(ctx: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
    const self: *BlockArena = @ptrCast(@alignCast(ctx));
    if (!self.isLast(memory)) return new_len <= memory.len;
    const head = self.head.?;
    const start = @intFromPtr(memory.ptr) - @intFromPtr(head.bytes().ptr);
    if (start + new_len > head.bytes().len) return false;
    head.end = start + new_len;
    return true;
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
}

fn free(ctx: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
    const self: *BlockArena = @ptrCast(@alignCast(ctx));
    if (self.isLast(memory)) self.head.?.end -= memory.len;
}
