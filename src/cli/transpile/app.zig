const std = @import("std");
const constant = @import("../shared/constant.zig");
const transpile = @import("../transpile.zig");
const Manifest = @import("../../build/Manifest.zig");
const WorkerName = @import("../../runtime/client/Worker/name.zig");

const Files = transpile.Files;
const Route = Manifest.RouteEntry;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const path = std.Io.Dir.path;

// Listed for `zx.server.handlers`; the browser build scans only those with `@client` components.
pub const Module = struct {
    path: []const u8,
    client: bool,
    // Whether a module with `@client` components is this one or imports it.
    in_client: bool,

    pub fn lessThan(_: void, a: Module, b: Module) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

pub const Component = struct {
    id: []const u8,
    name: []const u8,
    path: []const u8,
    route: []const u8,
    // Where to import it from, and its name there unless it is the whole file.
    module: []const u8,
    decl: ?[]const u8,

    fn lessThan(_: void, a: Component, b: Component) bool {
        return switch (std.mem.order(u8, a.path, b.path)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.lessThan(u8, a.id, b.id),
        };
    }
};

pub const Options = struct {
    routes: []const Route,
    modules: []const Module,
    components: []Component,
    build_id: u32,
};

// Adds `__$app.zig` and the files that go with it to `files`.
pub fn generate(arena: Allocator, files: *Files, options: Options) !void {
    // Putting files moves the map's keys.
    const paths = try arena.dupe([]const u8, files.keys());
    std.mem.sort([]const u8, paths, {}, lessThan);
    std.mem.sort(Component, options.components, {}, Component.lessThan);

    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    try writeRoutes(arena, w, options.routes);
    try writeModules(w, options, .all);
    try writeWorkers(arena, w, files, paths);
    try writeQueues(w, paths);
    try files.put(arena, constant.app_filename, try render(arena, &out));

    try writeModules(w, options, .client);
    try files.put(arena, constant.client_app_filename, try render(arena, &out));
    try putStyles(arena, files, paths);
}

// Formats what was written so far and starts over.
fn render(arena: Allocator, out: *Writer.Allocating) ![]const u8 {
    const ast: std.zig.Ast = try .parse(arena, try out.toOwnedSliceSentinel(0), .{ .mode = .zig });
    if (ast.errors.len > 0) return error.InvalidAppSource;
    return ast.renderAlloc(arena);
}

// What both the server and the browser look up. The browser's file leaves out the pages it
// doesn't need, so editing one doesn't rebuild it.
fn writeModules(w: *Writer, options: Options, which: enum { all, client }) !void {
    try w.writeAll("pub const components = [_]zx.client.ComponentMeta{\n");
    for (options.components) |component| try w.print(
        \\.{{
        \\    .type = .client,
        \\    .id = "{f}",
        \\    .name = "{f}",
        \\    .path = "{f}",
        \\    .import = zx.client.ComponentMeta.init(@import("{f}"){s}{s}),
        \\    .route = "{f}",
        \\}},
        \\
    , .{
        std.zig.fmtString(component.id),
        std.zig.fmtString(component.name),
        std.zig.fmtString(component.path),
        std.zig.fmtString(component.module),
        if (component.decl == null) "" else ".",
        component.decl orelse "",
        std.zig.fmtString(component.route),
    });
    try w.writeAll("};\n\npub const modules = .{\n");
    for (options.modules) |module| {
        if (which == .client and !module.in_client) continue;
        try w.print(".{{ \"{f}\", @import(\"{f}\"), {} }},\n", .{
            std.zig.fmtString(module.path), std.zig.fmtString(module.path), module.client,
        });
    }
    try w.print("}};\n\npub const build_id: u32 = 0x{x:0>8};\n\nconst zx = @import(\"zx\");\n\n", .{options.build_id});
}

// The routes made by the files in `paths`, or null without a `pages/` or `routes/` directory.
pub fn collectRoutes(arena: Allocator, files: *const Files) !?[]const Route {
    var found = false;
    var routes: std.ArrayList(Route) = .empty;
    var dirs: std.StringHashMapUnmanaged(void) = .empty;
    for (constant.route_dirnames) |root| {
        const start = routes.items.len;
        const is_pages = std.mem.eql(u8, root, "pages");
        for (files.keys()) |file| {
            if (!isBelow(file, root)) continue;
            found = true;
            const dir = path.dirnamePosix(file).?;
            if ((try dirs.getOrPut(arena, dir)).found_existing) continue;

            var route: Route = .{ .path = try pattern(arena, dir[root.len..]) };
            var is_route = false;
            inline for (.{ "page", "layout", "notfound", "error", "route", "proxy" }) |name| {
                const applies = is_pages or comptime (std.mem.eql(u8, name, "route") or std.mem.eql(u8, name, "proxy"));
                const import = try join(arena, dir, name);
                if (applies and files.contains(import)) {
                    @field(route, name ++ "_import") = import;
                    is_route = true;
                }
            }
            if (is_route) try routes.append(arena, route);
        }
        std.mem.sort(Route, routes.items[start..], {}, struct {
            fn lessThan(_: void, a: Route, b: Route) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lessThan);
    }
    return if (found) routes.items else null;
}

// The route of the page a component is in, or "" outside of `pages/`.
pub fn componentRoute(arena: Allocator, source_path: []const u8) ![]const u8 {
    _, const page = std.mem.cut(u8, source_path, "pages/") orelse return "";
    const dir = path.dirnamePosix(page) orelse return "/";
    return pattern(arena, try std.mem.concat(arena, u8, &.{ "/", dir }));
}

pub fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// `/blog/[id]/[..]` -> `/blog/:id/*`
fn pattern(arena: Allocator, dir: []const u8) ![]const u8 {
    if (dir.len == 0) return "/";
    const wildcards = try std.mem.replaceOwned(u8, arena, dir, "[..]", "*");
    const params = try std.mem.replaceOwned(u8, arena, wildcards, "[", ":");
    return std.mem.replaceOwned(u8, arena, params, "]", "");
}

fn isBelow(file: []const u8, dir: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, file, dir) orelse return false;
    return std.mem.startsWith(u8, rest, "/");
}

fn join(arena: Allocator, dir: []const u8, stem: []const u8) ![]const u8 {
    return arena.print("{s}/{s}.zig", .{ dir, stem });
}

fn writeRoutes(arena: Allocator, w: *Writer, routes: []const Route) !void {
    try w.writeAll("pub const routes = [_]zx.App.Route{\n");
    for (routes) |route| {
        try w.print(".{{\n.path = \"{f}\",\n", .{std.zig.fmtString(route.path)});
        inline for (.{ "page", "layout", "notfound", "error", "route", "proxy" }) |name| {
            if (@field(route, name ++ "_import")) |import| {
                try w.print(".{f} = @import(\"{f}\"),\n", .{ std.zig.fmtId(name), std.zig.fmtString(import) });
            }
        }
        try w.writeAll("},\n");
    }
    try w.writeAll("};\n\npub const RoutePaths = enum {\n");
    var seen: std.array_hash_map.String(void) = .empty;
    for (routes) |route| {
        if (route.isFolder()) continue;
        if ((try seen.getOrPut(arena, route.path)).found_existing) continue;
        try w.print("@\"{f}\",\n", .{std.zig.fmtString(route.path)});
    }
    try w.writeAll("};\n\n");
}

// `worker.zig` modules, keyed by `@typeName`; each is built into its own wasm.
fn writeWorkers(arena: Allocator, w: *Writer, files: *Files, paths: []const []const u8) !void {
    try w.writeAll("pub const workers = struct {\n");
    for (paths) |file| {
        if (!std.mem.eql(u8, path.basenamePosix(file), "worker.zig")) continue;
        for (constant.route_dirnames) |root| {
            if (isBelow(file, root)) break;
        } else continue;

        const type_name = WorkerName.typeNameFromPath(try arena.alloc(u8, file.len), file);
        const decl = try arena.print("    pub const @\"{f}\" = @import(\"{f}\");\n", .{
            std.zig.fmtString(type_name), std.zig.fmtString(file),
        });
        try w.writeAll(decl);
        const asset = WorkerName.asset(try arena.alloc(u8, type_name.len), type_name);
        const source = try std.mem.concat(arena, u8, &.{ "pub const workers = struct {\n", decl, "};\n" });
        try files.put(arena, try WorkerName.appFile(arena, asset), source);
    }
    try w.writeAll("};\n\n");
}

// Every `queue.zig`, for `zx.Queue` to find a stored job's function in.
fn writeQueues(w: *Writer, paths: []const []const u8) !void {
    try w.writeAll("pub const queues = struct {\n");
    for (paths) |file| {
        if (!std.mem.eql(u8, path.basenamePosix(file), "queue.zig")) continue;
        try w.print("    pub const @\"{f}\" = @import(\"{f}\");\n", .{ std.zig.fmtString(file), std.zig.fmtString(file) });
    }
    try w.writeAll("};\n\n");
}

// Every `style.zig`, for the program that writes the app's stylesheet.
fn putStyles(arena: Allocator, files: *Files, paths: []const []const u8) !void {
    var sheets: std.ArrayList([]const u8) = .empty;
    for (paths) |file| {
        if (!std.mem.eql(u8, path.basenamePosix(file), "style.zig")) continue;
        const source = files.get(file).?.?;
        if (constant.isStylesheet(source)) try sheets.append(arena, file);
    }
    // Outer files first, so a page's rules win over its parents'.
    std.mem.sort([]const u8, sheets.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.countScalar(u8, a, '/') < std.mem.countScalar(u8, b, '/');
        }
    }.lessThan);

    var out: Writer.Allocating = .init(arena);
    try out.writer.writeAll("pub const files = .{\n");
    for (sheets.items) |sheet| try out.writer.print("    @import(\"{f}\"),\n", .{std.zig.fmtString(sheet)});
    try out.writer.writeAll("};\n");
    try files.put(arena, constant.styles_filename, out.written());
}
