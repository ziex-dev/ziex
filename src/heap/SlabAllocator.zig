/// Small-object allocator for the vtree: vnodes, their child lists and instance
/// ids. Sizes are rounded to 8 bytes and carved from 64KiB slabs, with a free list
/// per size. (`std.heap.wasm_allocator` adds a word and rounds every block up to a
/// power of two: an 80-byte vnode would take 128.)
const SlabAllocator = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const granule = 8;
// Larger blocks go straight to the backing allocator.
const max_len = 256;
// Fills one 64KiB class of `std.heap.wasm_allocator`, which adds a word per block.
const slab_len = (64 * 1024) - 16;
const class_count = max_len / granule;
const slab_alignment: Alignment = .fromByteUnits(granule);

const FreeNode = struct { next: ?*FreeNode };

backing: Allocator,
free_lists: [class_count]?*FreeNode = @splat(null),
slabs: std.ArrayList([]u8) = .empty,
// Unused tail of the newest slab.
fresh: []u8 = &.{},

pub fn init(backing: Allocator) SlabAllocator {
    return .{ .backing = backing };
}

pub fn deinit(self: *SlabAllocator) void {
    for (self.slabs.items) |slab| self.backing.free(slab);
    self.slabs.deinit(self.backing);
    self.* = undefined;
}

pub fn allocator(self: *SlabAllocator) Allocator {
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

fn of(ptr: *anyopaque) *SlabAllocator {
    return @ptrCast(@alignCast(ptr));
}

// Size class for a block, or null when it isn't ours to serve.
fn classOf(len: usize, alignment: Alignment) ?usize {
    if (len == 0 or len > max_len or alignment.toByteUnits() > granule) return null;
    return (len - 1) / granule;
}

fn alloc(ptr: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
    const self = of(ptr);
    const class = classOf(len, alignment) orelse {
        return self.backing.rawAlloc(len, alignment, ret_addr);
    };
    if (self.free_lists[class]) |node| {
        self.free_lists[class] = node.next;
        return @ptrCast(node);
    }
    const size = (class + 1) * granule;
    if (self.fresh.len < size) {
        const slab = self.backing.alignedAlloc(u8, slab_alignment, slab_len) catch return null;
        self.slabs.append(self.backing, slab) catch {
            self.backing.free(slab);
            return null;
        };
        self.fresh = slab;
    }
    const block = self.fresh[0..size];
    self.fresh = self.fresh[size..];
    return block.ptr;
}

fn resize(
    ptr: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    new_len: usize,
    ret_addr: usize,
) bool {
    const self = of(ptr);
    const class = classOf(memory.len, alignment) orelse {
        if (classOf(new_len, alignment) != null) return false;
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    };
    return classOf(new_len, alignment) == class;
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

fn free(ptr: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
    const self = of(ptr);
    const class = classOf(memory.len, alignment) orelse {
        return self.backing.rawFree(memory, alignment, ret_addr);
    };
    const node: *FreeNode = @ptrCast(@alignCast(memory.ptr));
    node.* = .{ .next = self.free_lists[class] };
    self.free_lists[class] = node;
}
