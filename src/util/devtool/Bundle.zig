/// Sizes of the client wasm files a dev build installs, grouped by the Zig file each function came
/// from. Dev builds keep function names; what's counted is each function's own code, so shared code
/// a component pulls in shows up under the file that defines it.
const Bundle = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

// What `/.well-known/_zx/bundle` answers.
pub const Report = struct {
    files: []const File = &.{},
    // Unix milliseconds.
    at: i64 = 0,
};

pub const File = struct {
    // Under the static dir, e.g. `assets/_/app.dev.wasm`.
    path: []const u8,
    size: u64,
    code: u64 = 0,
    data: u64 = 0,
    // Names and debug info, which release builds leave out.
    debug: u64 = 0,
    // Code size before the last change; null until there was one.
    previous: ?u64 = null,
    // Largest first.
    modules: []const Module = &.{},
};

pub const Origin = enum { app, ziex, std, other };

pub const Module = struct {
    // Zig path of the file, e.g. `pages.network.page`.
    name: []const u8,
    origin: Origin,
    size: u64,
    previous: ?u64 = null,
    // Its functions and types, largest first, up to `max_items`.
    items: []const Item = &.{},
};

pub const Item = struct {
    name: []const u8,
    size: u64,
    previous: ?u64 = null,
};

pub const max_items = 30;

gpa: Allocator,
// The last measured build of each file, and the different one before it.
files: std.StringArrayHashMapUnmanaged(History) = .empty,
at: i64 = 0,

const History = struct { hash: u64, now: *Sizes, before: ?*Sizes = null };

const Sizes = struct {
    arena: std.heap.ArenaAllocator,
    size: u64,
    code: u64 = 0,
    data: u64 = 0,
    debug: u64 = 0,
    modules: std.StringArrayHashMapUnmanaged(Group) = .empty,

    const Group = struct { size: u64 = 0, items: std.StringArrayHashMapUnmanaged(u64) = .empty };

    fn destroy(self: *Sizes, gpa: Allocator) void {
        self.arena.deinit();
        gpa.destroy(self);
    }
};

pub fn deinit(self: *Bundle) void {
    for (self.files.keys(), self.files.values()) |path, h| {
        self.gpa.free(path);
        h.now.destroy(self.gpa);
        if (h.before) |b| b.destroy(self.gpa);
    }
    self.files.deinit(self.gpa);
}

pub fn isMeasured(url: []const u8) bool {
    return std.mem.endsWith(u8, url, ".dev.wasm");
}

// `path` is under the static dir. Bytes identical to the last build's change nothing.
pub fn add(self: *Bundle, path: []const u8, bytes: []const u8) !void {
    const hash = std.hash.Wyhash.hash(0, bytes);
    if (self.files.get(path)) |h| if (h.hash == hash) return;

    const sizes = try self.gpa.create(Sizes);
    sizes.* = .{ .arena = .init(self.gpa), .size = bytes.len };
    errdefer sizes.destroy(self.gpa);
    try measure(sizes, bytes);

    const entry = try self.files.getOrPut(self.gpa, path);
    if (entry.found_existing) {
        if (entry.value_ptr.before) |b| b.destroy(self.gpa);
        const before = entry.value_ptr.now;
        entry.value_ptr.* = .{ .hash = hash, .now = sizes, .before = before };
        return;
    }
    entry.key_ptr.* = self.gpa.dupe(u8, path) catch |err| {
        _ = self.files.pop();
        return err;
    };
    entry.value_ptr.* = .{ .hash = hash, .now = sizes };
}

pub fn toReport(self: *const Bundle, arena: Allocator) !Report {
    const files = try arena.alloc(File, self.files.count());
    for (files, self.files.keys(), self.files.values()) |*f, path, h| f.* = .{
        .path = path,
        .size = h.now.size,
        .code = h.now.code,
        .data = h.now.data,
        .debug = h.now.debug,
        .previous = if (h.before) |b| b.code else null,
        .modules = try modules(arena, h),
    };
    return .{ .files = files, .at = self.at };
}

fn modules(arena: Allocator, h: History) ![]const Module {
    var out: std.ArrayList(Module) = .empty;
    for (h.now.modules.keys(), h.now.modules.values()) |name, m| {
        const before: ?Sizes.Group = if (h.before) |b| b.modules.get(name) orelse .{} else null;
        var items: std.ArrayList(Item) = .empty;
        for (m.items.keys(), m.items.values()) |item, size| try items.append(arena, .{
            .name = item,
            .size = size,
            .previous = if (before) |b| b.items.get(item) orelse 0 else null,
        });
        if (before) |b| for (b.items.keys(), b.items.values()) |item, size| {
            if (!m.items.contains(item)) try items.append(arena, .{ .name = item, .size = 0, .previous = size });
        };
        std.mem.sort(Item, items.items, {}, larger(Item));
        try out.append(arena, .{
            .name = name,
            .origin = originOf(name),
            .size = m.size,
            .previous = if (before) |b| b.size else null,
            .items = items.items[0..@min(items.items.len, max_items)],
        });
    }
    if (h.before) |b| for (b.modules.keys(), b.modules.values()) |name, m| {
        if (!h.now.modules.contains(name)) try out.append(arena, .{ .name = name, .origin = originOf(name), .size = 0, .previous = m.size });
    };
    std.mem.sort(Module, out.items, {}, larger(Module));
    return out.items;
}

fn larger(comptime T: type) fn (void, T, T) bool {
    return struct {
        fn lessThan(_: void, a: T, b: T) bool {
            if (a.size != b.size) return a.size > b.size;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan;
}

// --- Names --- //

const Name = struct { module: []const u8, item: []const u8 };

// `pages.network.page.RequestHeader__func_12` is `RequestHeader` in `pages.network.page`. Zig names
// don't say where the file ends, so it's taken to be the last lowercase part before the item.
fn split(full: []const u8) Name {
    // Generic arguments hold dots of their own.
    const plain = full[0 .. std.mem.findAny(u8, full, "(") orelse full.len];
    if (std.mem.startsWith(u8, plain, "__") or std.mem.findScalar(u8, plain, '.') == null)
        return .{ .module = "(compiler)", .item = withoutId(plain) };
    var end: usize = std.mem.findScalar(u8, plain, '.').?;
    while (std.mem.findScalarPos(u8, plain, end + 1, '.')) |dot| {
        if (!std.ascii.isLower(plain[end + 1])) break;
        end = dot;
    }
    const rest = plain[end + 1 ..];
    return .{ .module = plain[0..end], .item = withoutId(rest[0 .. std.mem.findScalar(u8, rest, '.') orelse rest.len]) };
}

// The numbers in `__func_12` change from build to build.
fn withoutId(name: []const u8) []const u8 {
    for ([_][]const u8{ "__func_", "__struct_", "__anon_", "__enum_", "__union_" }) |marker| {
        if (std.mem.find(u8, name, marker)) |i| return name[0..i];
    }
    return name;
}

// By name only, so an app folder called e.g. `runtime` counts as Ziex.
fn originOf(module: []const u8) Origin {
    if (module.len == 0 or module[0] == '(') return .other;
    const first = module[0 .. std.mem.findScalar(u8, module, '.') orelse module.len];
    const ziex = [_][]const u8{ "runtime", "util", "component", "style", "element", "attr", "x", "root", "lang", "props", "prop", "event" };
    for (ziex) |z| if (std.mem.eql(u8, first, z)) return .ziex;
    @setEvalBranchQuota(20_000);
    inline for (comptime std.meta.declarations(std)) |decl| {
        if (std.mem.eql(u8, first, decl)) return .std;
    }
    // Files std reaches through a renamed declaration.
    for ([_][]const u8{ "array_list", "hash_map", "array_hash_map", "multi_array_list", "bit_set", "static_string_map", "linked_list", "compiler_rt", "ubsan_rt", "c" }) |z| if (std.mem.eql(u8, first, z)) return .std;
    return .app;
}

// --- Wasm --- //

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn byte(r: *Reader) !u8 {
        if (r.pos >= r.bytes.len) return error.InvalidWasm;
        defer r.pos += 1;
        return r.bytes[r.pos];
    }

    fn int(r: *Reader) !u32 {
        var result: u64 = 0;
        for (0..5) |i| {
            const b = try r.byte();
            result |= @as(u64, b & 0x7f) << @intCast(i * 7);
            if (b & 0x80 == 0) return std.math.cast(u32, result) orelse error.InvalidWasm;
        }
        return error.InvalidWasm;
    }

    // 64-bit limits are longer than `int` takes.
    fn skipInt(r: *Reader) !void {
        while (try r.byte() & 0x80 != 0) {}
    }

    fn take(r: *Reader, len: usize) ![]const u8 {
        if (len > r.bytes.len - r.pos) return error.InvalidWasm;
        defer r.pos += len;
        return r.bytes[r.pos..][0..len];
    }

    fn string(r: *Reader) ![]const u8 {
        return r.take(try r.int());
    }

    fn done(r: *const Reader) bool {
        return r.pos >= r.bytes.len;
    }
};

fn measure(sizes: *Sizes, bytes: []const u8) !void {
    const arena = sizes.arena.allocator();
    if (!std.mem.startsWith(u8, bytes, "\x00asm")) return error.InvalidWasm;
    var r: Reader = .{ .bytes = bytes, .pos = 8 };
    var imports: u32 = 0;
    var bodies: std.ArrayList(u32) = .empty;
    defer bodies.deinit(sizes.arena.child_allocator);
    var names: ?Reader = null;

    while (!r.done()) {
        const id = try r.byte();
        var section: Reader = .{ .bytes = try r.string() };
        switch (id) {
            0 => {
                sizes.debug += section.bytes.len;
                if (std.mem.eql(u8, try section.string(), "name")) names = section;
            },
            2 => imports = try importedFunctions(&section),
            10 => {
                sizes.code = section.bytes.len;
                for (0..try section.int()) |_| {
                    const body = try section.string();
                    try bodies.append(sizes.arena.child_allocator, @intCast(body.len));
                }
            },
            11 => sizes.data = section.bytes.len,
            else => {},
        }
    }

    var named: u64 = 0;
    if (names) |*n| while (!n.done()) {
        const kind = try n.byte();
        var sub: Reader = .{ .bytes = try n.string() };
        if (kind != 1) continue;
        for (0..try sub.int()) |_| {
            const index = try sub.int();
            const name = try sub.string();
            if (index < imports or index - imports >= bodies.items.len) continue;
            const size = bodies.items[index - imports];
            named += size;
            try count(arena, sizes, split(name), size);
        }
    };
    var total: u64 = 0;
    for (bodies.items) |b| total += b;
    if (total > named) try count(arena, sizes, .{ .module = "(unnamed)", .item = "functions" }, total - named);
}

// Copies the names it keeps: they point into the file.
fn count(arena: Allocator, sizes: *Sizes, name: Name, size: u64) !void {
    const m = try sizes.modules.getOrPut(arena, name.module);
    if (!m.found_existing) {
        m.key_ptr.* = try arena.dupe(u8, name.module);
        m.value_ptr.* = .{};
    }
    m.value_ptr.size += size;
    const item = try m.value_ptr.items.getOrPut(arena, name.item);
    if (!item.found_existing) {
        item.key_ptr.* = try arena.dupe(u8, name.item);
        item.value_ptr.* = 0;
    }
    item.value_ptr.* += size;
}

fn importedFunctions(r: *Reader) !u32 {
    var functions: u32 = 0;
    for (0..try r.int()) |_| {
        _ = try r.string();
        _ = try r.string();
        switch (try r.byte()) {
            0 => {
                functions += 1;
                _ = try r.int();
            },
            1 => {
                _ = try r.byte();
                try limits(r);
            },
            2 => try limits(r),
            3 => _ = try r.take(2),
            4 => {
                _ = try r.byte();
                _ = try r.int();
            },
            else => return error.InvalidWasm,
        }
    }
    return functions;
}

fn limits(r: *Reader) !void {
    const flags = try r.byte();
    try r.skipInt();
    if (flags & 1 != 0) try r.skipInt();
}
