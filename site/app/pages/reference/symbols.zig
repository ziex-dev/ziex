// Names the docs mention, checked against the framework at comptime: a renamed or removed
// API fails the site build. Each one links to its source. The names and the source
// positions come from build/docs_index.zig.

pub fn href(name: []const u8) ?[]const u8 {
    return map.get(name);
}

// `component` with each `<code>` that names an API linked to its source. Code already inside a link is kept.
pub fn link(arena: zx.Allocator, component: zx.Component) zx.Component {
    if (component != .element) return component;
    var element = component.element;
    if (element.tag == .a or element.tag == .pre) return component;
    const children = element.children orelse return component;

    if (element.tag == .code) {
        if (children.len != 1 or children[0] != .text) return component;
        const target = href(children[0].text) orelse return component;
        const attributes = arena.dupe(zx.Element.Attribute, &.{
            .{ .name = "href", .value = target },
            .{ .name = "class", .value = "symbol-link" },
            .{ .name = "target", .value = "_blank" },
            .{ .name = "rel", .value = "noopener noreferrer" },
        }) catch return component;
        const inner = arena.dupe(zx.Component, &.{component}) catch return component;
        return .{ .element = .{ .tag = .a, .attributes = attributes, .children = inner } };
    }

    const linked = arena.alloc(zx.Component, children.len) catch return component;
    for (children, linked) |child, *out| out.* = link(arena, child);
    element.children = linked;
    element.static = false;
    return .{ .element = element };
}

// The snippet's name, once it is known to exist in `file`.
pub fn section(comptime file: []const u8, comptime name: []const u8) []const u8 {
    if (!@hasDecl(index.sections, file ++ "/" ++ name)) @compileError("docs: no snippet `" ++ name ++ "` in " ++ file);
    return name;
}

const map: std.StaticStringMap([]const u8) = blk: {
    @setEvalBranchQuota(2_000_000);
    for (index.commands) |command| checkCommand(command);
    var entries: []const struct { []const u8, []const u8 } = &.{};
    for (index.prose) |name| {
        const found = resolve(name) orelse @compileError("docs: `" ++ name ++ "` is in the docs but not in the framework");
        if (found) |loc| entries = entries ++ .{.{ name, url(loc) }};
    }
    for (index.code) |name| {
        const found = resolve(name) orelse continue;
        if (found) |loc| entries = entries ++ .{.{ name, url(loc) }};
    }
    break :blk .initComptime(entries);
};

fn url(comptime loc: index.Loc) []const u8 {
    const file = zx.info.repository ++ "/blob/main/src/" ++ loc.path;
    return if (loc.line > 1) file ++ std.fmt.comptimePrint("#L{d}", .{loc.line}) else file;
}

// What `name` starts from: a namespace, or a handler argument as the docs call it.
fn rootOf(comptime name: []const u8, comptime path: []const u8) type {
    if (name.len == 0) return if (std.mem.startsWith(u8, path, ".app.") or std.mem.startsWith(u8, path, ".cli."))
        InitOptions
    else if (std.mem.startsWith(u8, path, ".options."))
        zx.mcp.Endpoint
    else
        zx.App.Config;
    return @field(struct {
        const zx = zx_module;
        const std = std_module;
        const ctx = zx_module.Page;
        const page = zx_module.Page;
        const layout = zx_module.Layout;
        const route = zx_module.Route;
        const proxy = zx_module.Proxy;
        const socket = zx_module.Route.Socket;
        const request = zx_module.http.Request;
        const response = zx_module.http.Response;
        const hooks = zx_module.Hooks;
    }, name);
}

// Null when a name along the path is missing; an inner null when it exists outside `src`.
fn resolve(comptime path: []const u8) ??index.Loc {
    var end = std.mem.findScalar(u8, path, '.').?;
    var parent = rootOf(path[0..end], path);
    var loc: ?index.Loc = null;
    while (end < path.len and path[end] == '.') {
        const start = end + 1;
        end = start;
        while (end < path.len and (path[end] == '_' or std.ascii.isAlphanumeric(path[end]))) end += 1;
        const name = path[start..end];
        const C = container(parent) orelse return null;
        // A compile error on the server, so its names come from the index.
        if (C == zx_module.client and std.mem.eql(u8, name, "web")) return resolveWeb(path[end..]);
        if (@hasDecl(C, name)) {
            const D = @TypeOf(@field(C, name));
            if (D == type) {
                parent = @field(C, name);
                loc = locationOf(parent) orelse memberLocation(C, name);
            } else if (isGeneric(D)) {
                parent = @field(C, name)(struct { value: u32 });
                loc = locationOf(parent) orelse memberLocation(C, name);
            } else {
                parent = D;
                // `zx.kv` is an instance: its type says more than the variable.
                loc = if (container(D) != null) locationOf(D) orelse memberLocation(C, name) else memberLocation(C, name);
            }
        } else if (@hasField(C, name)) {
            parent = @FieldType(C, name);
            loc = memberLocation(C, name);
        } else return null;

        if (end < path.len and path[end] == '(') {
            end = closing(path, end) + 1;
            if (@typeInfo(parent) == .@"fn") parent = @typeInfo(parent).@"fn".return_type orelse return @as(?index.Loc, loc);
        }
    }
    return @as(?index.Loc, loc);
}

// `rest` follows `zx.client.web`; only its first name is checked.
fn resolveWeb(comptime rest: []const u8) ??index.Loc {
    var end: usize = @min(rest.len, 1);
    while (end < rest.len and (rest[end] == '_' or std.ascii.isAlphanumeric(rest[end]))) end += 1;
    return @as(?index.Loc, lookup("runtime.client.web" ++ rest[0..end]) orelse return null);
}

fn container(comptime T: type) ?type {
    return switch (@typeInfo(T)) {
        .optional => |o| container(o.child),
        .error_union => |e| container(e.payload),
        .pointer => |p| if (p.size == .one) container(p.child) else null,
        .@"struct", .@"union", .@"enum", .@"opaque" => T,
        else => null,
    };
}

// `fn (comptime T: type) type`
fn isGeneric(comptime F: type) bool {
    if (@typeInfo(F) != .@"fn") return false;
    const info = @typeInfo(F).@"fn";
    return info.param_types.len == 1 and info.param_types[0] == type and info.return_type == type;
}

fn closing(comptime path: []const u8, comptime open: usize) usize {
    var depth: usize = 0;
    for (path[open..], open..) |c, i| switch (c) {
        '(' => depth += 1,
        ')' => {
            depth -= 1;
            if (depth == 0) return i;
        },
        else => {},
    };
    @compileError("docs: unclosed `(` in `" ++ path ++ "`");
}

fn locationOf(comptime T: type) ?index.Loc {
    const C = container(T) orelse return null;
    return lookup(keyOf(C));
}

fn memberLocation(comptime C: type, comptime name: []const u8) ?index.Loc {
    return lookup(keyOf(C) ++ "." ++ name);
}

fn lookup(comptime key: []const u8) ?index.Loc {
    return if (@hasDecl(index.decls, key)) @field(index.decls, key) else null;
}

// `@typeName` without the arguments of generics; the build options are a module of their own.
fn keyOf(comptime T: type) []const u8 {
    var out: []const u8 = "";
    var depth: usize = 0;
    var from: usize = 0;
    const name = @typeName(T);
    for (name, 0..) |c, i| switch (c) {
        '(' => {
            if (depth == 0) out = out ++ name[from..i];
            depth += 1;
        },
        ')' => {
            depth -= 1;
            from = i + 1;
        },
        else => {},
    };
    out = out ++ name[from..];
    return if (std.mem.startsWith(u8, out, "Options")) "build.init." ++ out else out;
}

// `zx <command> [--flag]...`
fn checkCommand(comptime text: []const u8) void {
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    const name = words.next() orelse return;
    const command = for (cli_args.commands) |c| {
        if (std.mem.eql(u8, @tagName(c.name), name)) break c;
    } else @compileError("docs: the CLI has no command `zx " ++ name ++ "`");
    while (words.next()) |word| {
        if (!std.mem.startsWith(u8, word, "--")) continue;
        const flag = word[2 .. std.mem.findScalar(u8, word, '=') orelse word.len];
        for (command.named_args) |arg| {
            if (std.mem.eql(u8, arg.name, flag)) break;
        } else @compileError("docs: `zx " ++ name ++ "` has no flag `--" ++ flag ++ "`");
    }
}

const zx_module = zx;
const std_module = std;

const index = @import("docs_index");
const cli_args = @import("cli_args");
const InitOptions = @import("initoptions");
const zx = @import("zx");
const std = @import("std");
