// The playground's editor services, in their own Web Worker so they answer while a
// build runs in `../worker.zig`: the zx language server (highlighting,
// ZLS completion, hover, diagnostics) and formatting.
const std = @import("std");
const zx = @import("zx");
const kit = @import("kit");
const assets = @import("../assets.zig");
const Modules = @import("../build/modules.zig").Modules;
const Module = @import("../build/modules.zig").Module;

const wasi = kit.wasi;
const Node = wasi.Node;
const gpa = zx.allocator;

pub const Formatted = struct { ok: bool, text: []const u8 };

/// Formats a `.zx` file with `zx fmt`, or `.zig`/`.zon` with the Zig formatter.
pub fn format(a: std.mem.Allocator, name: []const u8, content: []const u8) error{FormatFailed}!Formatted {
    return formatFile(a, name, content) catch |err| {
        std.log.err("format: {t}", .{err});
        return error.FormatFailed;
    };
}

fn formatFile(a: std.mem.Allocator, name: []const u8, content: []const u8) !Formatted {
    if (std.mem.endsWith(u8, name, ".zig") or std.mem.endsWith(u8, name, ".zon")) {
        const src = try a.dupeSentinel(u8, content, 0);
        const tree = try std.zig.Ast.parse(a, src, .{ .mode = if (std.mem.endsWith(u8, name, ".zon")) .zon else .zig });
        if (tree.errors.len > 0) {
            var w: std.Io.Writer.Allocating = .init(a);
            for (tree.errors) |e| {
                const loc = tree.tokenLocation(0, e.token);
                try w.writer.print("{s}:{d}:{d}: error: ", .{ name, loc.line + 1, loc.column + 1 });
                try tree.renderError(e, &w.writer);
                try w.writer.writeByte('\n');
            }
            return .{ .ok = false, .text = w.written() };
        }
        return .{ .ok = true, .text = try tree.renderAlloc(a) };
    }
    if (!std.mem.endsWith(u8, name, ".zx")) return .{ .ok = false, .text = try a.print("No formatter for {s}", .{name}) };

    try assets.loadTools();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const cwd = try Node.newDir(arena.allocator());
    try cwd.writePath(name, content);
    var p = try wasi.Process.init(&.{ "zx", "fmt", "--stdout", name }, &.{.{ .name = ".", .dir = cwd }});
    defer p.deinit();
    _ = try wasi.run(&p, assets.zx_module, .{});
    // Older zx exits 0 with no output when the file doesn't parse.
    const failed = p.exit_code != 0 or (p.stdout().len == 0 and content.len > 0);
    if (failed) return .{ .ok = false, .text = try a.dupe(u8, orDefault(p.stderr(), "zx fmt failed")) };
    return .{ .ok = true, .text = try a.dupe(u8, p.stdout()) };
}

/// The Zig `zx transpile` makes of one `.zx` file, its source map in trailing comments.
pub fn transpile(a: std.mem.Allocator, name: []const u8, content: []const u8) error{TranspileFailed}!Formatted {
    return transpileFile(a, name, content) catch |err| {
        std.log.err("transpile: {t}", .{err});
        return error.TranspileFailed;
    };
}

fn transpileFile(a: std.mem.Allocator, name: []const u8, content: []const u8) !Formatted {
    try assets.loadTools();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const cwd = try Node.newDir(arena.allocator());
    try cwd.writePath(name, content);
    var p = try wasi.Process.init(&.{ "zx", "transpile", name, "--map", "inline" }, &.{.{ .name = ".", .dir = cwd }});
    defer p.deinit();
    const ran = try wasi.run(&p, assets.zx_module, .{});
    if (!ran or p.exit_code != 0) return .{ .ok = false, .text = try a.dupe(u8, orDefault(p.stderr(), "zx transpile failed")) };
    return .{ .ok = true, .text = try a.dupe(u8, p.stdout()) };
}

/// Sends one JSON-RPC message to the zx language server (with ZLS, inside
/// `zx.wasm`) and returns what it answers: responses, diagnostics, logs.
pub fn lsp(a: std.mem.Allocator, message: []const u8) error{ServerFailed}![]const []const u8 {
    return answer(a, message) catch |err| {
        std.log.err("language server: {t}", .{err});
        return error.ServerFailed;
    };
}

fn answer(a: std.mem.Allocator, message: []const u8) ![]const []const u8 {
    const server = try languageServer();
    errdefer {
        server.deinit();
        lsp_ready = false;
    }
    var out: std.ArrayList([]const u8) = .empty;
    if (uriOf(message)) |uri| {
        const in_build = std.mem.endsWith(u8, uri, "/build.zig");
        const is_stale = configured and (in_build != for_build or modules_changed);
        for_build = in_build;
        if (is_stale) {
            try out.appendSlice(a, try server.send(a, try a.print(
                \\{{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{{"settings":{{"zls":{s}}}}}}}
            , .{try zlsConfig(a)})));
            modules_changed = false;
        }
    }
    try out.appendSlice(a, try server.send(a, message));
    return out.items;
}

// What `@import` finds by name depends on the file: `kit` in build.zig is its build.zig.
// ZLS takes one list, so it's told again when a message is about the other kind.
var modules: Modules = .{};
var modules_arena: std.heap.ArenaAllocator = .init(gpa);
var module_files: ?*Node = null;
var modules_changed = false;
var for_build = false;
// Whether ZLS has asked for its settings yet.
var configured = false;

/// The modules of the open project, for the language server.
pub fn setModules(given: Modules) error{ModulesFailed}!void {
    return replaceModules(given) catch |err| {
        std.log.err("modules: {t}", .{err});
        return error.ModulesFailed;
    };
}

fn replaceModules(given: Modules) !void {
    _ = modules_arena.reset(.free_all);
    modules = .{};
    module_files = null;
    const arena = modules_arena.allocator();
    const files = try Node.newDir(arena);
    for (given.sources) |source| try files.writePath(source.name, source.content);
    modules = .{ .app = try dupeList(arena, given.app), .build = try dupeList(arena, given.build) };
    module_files = files;
    modules_changed = true;
    if (lsp_ready) try mountModules();
}

fn dupeList(arena: std.mem.Allocator, list: ?[]const Module) ![]const Module {
    const from = list orelse return &.{};
    const out = try arena.alloc(Module, from.len);
    for (out, from) |*to, module| to.* = .{ .name = try arena.dupe(u8, module.name), .path = try serverPath(arena, module.path) };
    return out;
}

// The project is at the server's root, the playground's ziex at `/zx`.
fn serverPath(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (std.mem.cutPrefix(u8, path, "../ziex-dev/ziex/")) |rest| return arena.print("/zx/{s}", .{rest});
    if (std.mem.cutPrefix(u8, path, "../")) |rest| return arena.print("/packages/{s}", .{rest});
    return arena.print("/{s}", .{path});
}

fn mountModules() !void {
    lsp_root.children.clearRetainingCapacity();
    try lsp_root.put("zx", assets.zx_dir);
    try lsp_root.put("packages", assets.packages_dir);
    const files = module_files orelse return;
    for (files.children.keys(), files.children.values()) |name, node| try lsp_root.put(name, node);
}

fn uriOf(message: []const u8) ?[]const u8 {
    const key = "\"uri\":\"";
    const at = std.mem.find(u8, message, key) orelse return null;
    const uri = message[at + key.len ..];
    return uri[0 .. std.mem.findScalar(u8, uri, '"') orelse return null];
}

/// ZLS settings for the playground: `zx` resolves to the bundled sources (under /zx).
fn zlsConfig(a: std.mem.Allocator) ![]const u8 {
    const own = [_]Module{ .{ .name = "zx", .path = "/zx/src/root.zig" }, .{ .name = "ziex", .path = "/zx/build.zig" } };
    const project = (if (for_build) modules.build else modules.app) orelse &.{};
    return std.json.Stringify.valueAlloc(a, .{
        .prefer_ast_check_as_child_process = false,
        .import_extensions = .{"zx"},
        .modules = try std.mem.concat(a, Module, &.{ &own, project }),
    }, .{});
}

fn settings(a: std.mem.Allocator) anyerror![]const u8 {
    configured = true;
    modules_changed = false;
    return zlsConfig(a);
}

var lsp_program: kit.lsp.Program = undefined;
var lsp_ready = false;
var lsp_root: *Node = undefined;

fn languageServer() !*kit.lsp.Program {
    if (lsp_ready) return &lsp_program;
    try assets.loadTools();
    // `@import("zx")` resolves through ZIEX_MODULE_PATH; the std lib comes from /lib.
    lsp_root = try Node.newDir(gpa);
    try mountModules();
    configured = false;
    try lsp_program.start(.{
        .module = assets.zx_module,
        .args = &.{"zx.wasm"},
        .env = &.{"ZIEX_MODULE_PATH=/zx/src/root.zig"},
        .preopens = &.{
            .{ .name = ".", .dir = lsp_root },
            .{ .name = "/zx", .dir = assets.zx_dir },
            .{ .name = "/lib", .dir = assets.lib_dir },
            .{ .name = "/cache", .dir = try Node.newDir(gpa) },
        },
        .settings = settings,
    });
    lsp_ready = true;
    return &lsp_program;
}

pub const Source = struct { name: []const u8, content: []const u8 };

/// A zx or Zig std source the language server links to (`zx/src/...`, `lib/std/...`,
/// `std/...`) or of a module, for viewing. Paths are as the server sees them, without the leading `/`.
pub fn readFile(a: std.mem.Allocator, path: []const u8) error{ReadFailed}!Source {
    return findSource(a, path) catch |err| {
        std.log.err("read source: {t}", .{err});
        return error.ReadFailed;
    };
}

fn findSource(a: std.mem.Allocator, path: []const u8) !Source {
    try assets.loadTools();
    const content = if (std.mem.startsWith(u8, path, "zx/"))
        assets.zx_dir.readPath(path["zx/".len..])
    else if (std.mem.startsWith(u8, path, "lib/"))
        assets.lib_dir.readPath(path["lib/".len..])
    else if (std.mem.startsWith(u8, path, "std/"))
        assets.lib_dir.readPath(path)
    else if (module_files) |files|
        files.readPath(path)
    else
        null;
    return .{ .name = try a.dupe(u8, path), .content = try a.dupe(u8, content orelse return error.FileNotFound) };
}

/// Loads the language server's files ahead of the first request.
pub fn warm() void {
    assets.loadTools() catch {};
}

fn orDefault(s: []const u8, default: []const u8) []const u8 {
    return if (std.mem.trim(u8, s, &std.ascii.whitespace).len == 0) default else s;
}
