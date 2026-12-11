/// Bump allocator for one render's component tree. Fixed-size chunks are kept and
/// rewound on `reset`, so a steady render reuses the same memory. (std's
/// ArenaAllocator merges its chunks into one bigger buffer on reset; under the
/// wasm allocator's power-of-two classes the outgrown buffers are stranded.)
const RenderArena = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

// Fills one 1MiB class of `std.heap.wasm_allocator`, which adds a word per block.
const chunk_len = (1 << 20) - 16;
// Larger requests get their own block, freed on `reset`.
const max_bump_len = chunk_len / 4;

backing: Allocator,
chunks: std.ArrayList([]u8) = .empty,
oversized: std.ArrayList([]u8) = .empty,
// Chunk being bumped, and the offset of its first free byte.
chunk: usize = 0,
end: usize = 0,

pub fn init(backing: Allocator) RenderArena {
    return .{ .backing = backing };
}

pub fn deinit(self: *RenderArena) void {
    self.freeOversized();
    for (self.chunks.items) |chunk| self.backing.free(chunk);
    self.chunks.deinit(self.backing);
    self.oversized.deinit(self.backing);
    self.* = undefined;
}

// Drops everything allocated, keeping the chunks for the next render.
pub fn reset(self: *RenderArena) void {
    self.freeOversized();
    self.chunk = 0;
    self.end = 0;
}

pub fn capacity(self: *const RenderArena) usize {
    return self.chunks.items.len * chunk_len;
}

pub fn allocator(self: *RenderArena) Allocator {
    return .{
        .ptr = self,
        .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        },
    };
}

fn of(ptr: *anyopaque) *RenderArena {
    return @ptrCast(@alignCast(ptr));
}

fn freeOversized(self: *RenderArena) void {
    for (self.oversized.items) |block| self.backing.free(block);
    self.oversized.clearRetainingCapacity();
}

// Only the latest bump allocation can change size in place.
fn isLast(self: *const RenderArena, memory: []u8) bool {
    if (self.chunk >= self.chunks.items.len) return false;
    const chunk = self.chunks.items[self.chunk];
    return memory.ptr + memory.len == chunk.ptr + self.end;
}

fn alloc(ptr: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
    const self = of(ptr);
    if (len > max_bump_len) {
        const block = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.oversized.append(self.backing, block[0..len]) catch {
            self.backing.rawFree(block[0..len], alignment, ret_addr);
            return null;
        };
        return block;
    }
    while (true) {
        if (self.chunk == self.chunks.items.len) {
            const chunk = self.backing.alloc(u8, chunk_len) catch return null;
            self.chunks.append(self.backing, chunk) catch {
                self.backing.free(chunk);
                return null;
            };
        }
        const chunk = self.chunks.items[self.chunk];
        const base = @intFromPtr(chunk.ptr);
        const start = alignment.forward(base + self.end) - base;
        if (start + len <= chunk.len) {
            self.end = start + len;
            return chunk.ptr + start;
        }
        self.chunk += 1;
        self.end = 0;
    }
}

fn resize(ptr: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
    const self = of(ptr);
    if (!self.isLast(memory)) return new_len <= memory.len;
    const start = self.end - memory.len;
    if (start + new_len > self.chunks.items[self.chunk].len) return false;
    self.end = start + new_len;
    return true;
}

fn remap(
    ptr: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    new_len: usize,
    ret_addr: usize,
) ?[*]u8 {
    return if (resize(ptr, memory, alignment, new_len, ret_addr)) memory.ptr else null;
}

fn free(ptr: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
    const self = of(ptr);
    if (self.isLast(memory)) self.end -= memory.len;
}
