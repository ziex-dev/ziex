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

pub fn parse(gpa: Allocator, source: [:0]const u8, options: ParseOptions) !ParseResult {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const tree = try Parse.parse(arena, source, options.lang);
    return transpile(gpa, arena, &tree, options);
}

// `arena` holds what the result doesn't need.
pub fn transpile(gpa: Allocator, arena: Allocator, tree: *const Parse, options: ParseOptions) !ParseResult {
    var diagnostics = try check.validate(gpa, tree);
    errdefer diagnostics.deinit();

    const has_map = options.map != .none;
    const transpiled = try Transpile.transpile(arena, tree, .{ .sourcemap = has_map, .path = options.path });
    const zx_source = try gpa.dupeSentinel(u8, transpiled.source, 0);
    const zig_ast: std.zig.Ast = try .parse(gpa, zx_source, .{ .mode = .zig });
    const zig_source = if (has_map or zig_ast.errors.len > 0) zx_source else try zig_ast.renderAlloc(arena);

    var components: std.ArrayList(ClientComponentMetadata) = .empty;
    for (transpiled.client_components) |component| {
        try components.append(gpa, .{
            .type = component.type,
            .name = try gpa.dupe(u8, component.name),
            .path = try gpa.dupe(u8, component.path),
            .id = try gpa.dupe(u8, component.id),
        });
    }

    return .{
        .zig_ast = zig_ast,
        .zx_source = zx_source,
        .zig_source = try gpa.dupeSentinel(u8, zig_source, 0),
        .client_components = components,
        .sourcemap = if (transpiled.sourcemap) |map| try map.dupe(gpa) else null,
        .diagnostics = diagnostics,
    };
}

pub const ParseResult = struct {
    zig_ast: std.zig.Ast,
    zx_source: [:0]const u8,
    zig_source: [:0]const u8,
    client_components: std.ArrayList(ClientComponentMetadata),
    sourcemap: ?PositionMap = null,
    diagnostics: check.DiagnosticList,

    pub fn deinit(self: *ParseResult, gpa: Allocator) void {
        self.zig_ast.deinit(gpa);
        gpa.free(self.zx_source);
        gpa.free(self.zig_source);
        for (self.client_components.items) |component| {
            gpa.free(component.name);
            gpa.free(component.path);
            gpa.free(component.id);
        }
        self.client_components.deinit(gpa);
        if (self.sourcemap) |*map| map.deinit();
        self.diagnostics.deinit();
    }
};
