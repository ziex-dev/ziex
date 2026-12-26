const std = @import("std");
const Allocator = std.mem.Allocator;

const Parse = @import("Parse.zig");
const Render = @import("Render.zig");
const Transpile = @import("Transpile.zig");
const sourcemap = @import("sourcemap.zig");

pub const check = @import("Ast/check.zig");
pub const ClientComponentMetadata = Transpile.ClientComponentMetadata;
pub const PositionMap = sourcemap.PositionMap;
pub const SourceMap = PositionMap;

pub fn fmt(gpa: Allocator, source: [:0]const u8) !FmtResult {
    var tree = try Parse.parse(gpa, source, .zx);
    defer tree.deinit(gpa);

    var diagnostics = try check.validate(gpa, &tree);
    errdefer diagnostics.deinit();

    return .{
        .source = if (diagnostics.hasErrors()) null else try Render.renderAlloc(gpa, &tree),
        .diagnostics = diagnostics,
    };
}

pub const FmtResult = struct {
    // Null when `diagnostics` contains errors.
    source: ?[:0]const u8,
    diagnostics: check.DiagnosticList,

    pub fn deinit(self: *FmtResult, gpa: Allocator) void {
        if (self.source) |source| gpa.free(source);
        self.diagnostics.deinit();
    }
};

pub const ParseOptions = struct {
    pub const MapMode = union(enum) {
        none,
        file: []const u8,
        inlined,
    };

    path: ?[]const u8 = null,
    map: MapMode = .none,
    lang: Parse.Language = .zx,
};

pub fn parse(gpa: Allocator, source: [:0]const u8, options: ParseOptions) !Parsed {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = .init(gpa);
    errdefer arena.deinit();

    // The result points into the tree.
    const tree = try Parse.parse(arena.allocator(), source, options.lang);
    return .{ .arena = arena, .value = try transpile(arena.allocator(), &tree, options) };
}

pub const Parsed = struct {
    arena: *std.heap.ArenaAllocator,
    value: Result,

    pub fn deinit(self: Parsed) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self.arena);
    }
};

// The result lives as long as `arena` and `tree`.
pub fn transpile(arena: Allocator, tree: *const Parse, options: ParseOptions) !Result {
    const diagnostics = try check.validate(arena, tree);
    const transpiled = try Transpile.transpile(arena, tree, .{ .sourcemap = options.map != .none, .path = options.path });
    return .{
        .zig_source = transpiled.source,
        .client_components = transpiled.client_components,
        .sourcemap = transpiled.sourcemap,
        .diagnostics = diagnostics,
    };
}

pub const Result = struct {
    zig_source: [:0]const u8,
    client_components: []const ClientComponentMetadata,
    sourcemap: ?PositionMap,
    diagnostics: check.DiagnosticList,
};
