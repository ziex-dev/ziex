const std = @import("std");
const lang = @import("lang");
const text = @import("../text.zig");

const Ast = std.zig.Ast;
const Parse = lang.Parse;
const Diagnostic = lang.Ast.check.Diagnostic;
const isComponent = lang.Ast.check.elements.isComponent;

pub const Field = struct {
    name: []const u8,
    type: []const u8,
    default: ?[]const u8,
    doc: []const u8,
};

pub const Component = struct {
    name: []const u8,
    // `CardProps`, or `struct` when declared inline.
    type_name: []const u8,
    fields: []const Field,

    pub fn field(c: Component, name: []const u8) ?Field {
        for (c.fields) |f| if (std.mem.eql(u8, f.name, name)) return f;
        return null;
    }

    // `name: type = default` and its doc comment, as hover markdown.
    pub fn fieldMarkdown(c: Component, arena: std.mem.Allocator, f: Field) ![]const u8 {
        return arena.print("```zig\n{s}: {s}{s}{s}\n```\nProp of `{s}` ({s}){s}{s}", .{
            f.name,
            f.type,
            if (f.default != null) " = " else "",
            f.default orelse "",
            c.name,
            if (f.default != null) "optional" else "required",
            if (f.doc.len > 0) "\n\n" else "",
            f.doc,
        });
    }
};

// Reads an `@import`ed file by absolute path: open editor buffers first, then disk. Modules
// are found by name.
pub const Reader = struct {
    ctx: *anyopaque = undefined,
    readFn: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, path: []const u8) ?[]const u8 = null,
    modulePathFn: ?*const fn (ctx: *anyopaque, name: []const u8) ?[]const u8 = null,

    fn modulePath(r: Reader, name: []const u8) ?[]const u8 {
        const f = r.modulePathFn orelse return null;
        return f(r.ctx, name);
    }

    fn read(r: Reader, arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
        const f = r.readFn orelse return null;
        return f(r.ctx, arena, path);
    }
};

const File = struct {
    path: []const u8,
    tree: Ast,
};

const Ref = struct {
    file: *const File,
    node: Ast.Node.Index,
};

// Resolves component tags to their props from source, without a build. Holds the parsed
// files of one request.
pub const Resolver = struct {
    arena: std.mem.Allocator,
    reader: Reader,
    files: std.StringHashMapUnmanaged(*const File) = .empty,
    root: *const File,

    // `tree` is the document at `path`, which may be empty.
    pub fn init(arena: std.mem.Allocator, path: []const u8, tree: *const Parse, reader: Reader) !Resolver {
        var r: Resolver = .{ .arena = arena, .reader = reader, .root = undefined };
        r.root = try r.addFile(path, try text.zlsView(arena, tree));
        return r;
    }

    fn addFile(r: *Resolver, path: []const u8, zig: []const u8) !*const File {
        const f = try r.arena.create(File);
        f.* = .{ .path = path, .tree = try Ast.parse(r.arena, try r.arena.dupeSentinel(u8, zig, 0), .{}) };
        if (path.len > 0) try r.files.put(r.arena, path, f);
        return f;
    }

    fn open(r: *Resolver, path: []const u8) !?*const File {
        const source = r.reader.read(r.arena, path) orelse return null;
        if (std.mem.endsWith(u8, path, ".zig")) return try r.addFile(path, source);
        const tree = try Parse.parse(r.arena, try r.arena.dupeSentinel(u8, source, 0), .zx);
        return try r.addFile(path, try text.zlsView(r.arena, &tree));
    }

    fn file(r: *Resolver, path: []const u8) ?*const File {
        if (r.files.get(path)) |f| return f;
        return r.open(path) catch null;
    }

    // The props of the component `tag` (`Card`, `ui.Card`) names in the document;
    // null when it isn't a function taking a struct of props this can read.
    pub fn component(r: *Resolver, tag: []const u8) ?Component {
        var parts = std.mem.splitScalar(u8, tag, '.');
        var ref = r.lookup(.{ .file = r.root, .node = .root }, parts.first(), 0) orelse return null;
        while (parts.next()) |name| ref = r.lookup(ref, name, 0) orelse return null;

        const tree = &ref.file.tree;
        var buf: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buf, ref.node) orelse return null;
        var it = proto.iterate(tree);
        while (it.next()) |param| {
            if (param.anytype_ellipsis3 != null) return null;
            const type_node = param.type_expr orelse continue;
            if (paramKind(tree.getNodeSource(type_node)) != .props) continue;

            const props = r.fieldsOf(.{ .file = ref.file, .node = type_node }) orelse return null;
            return .{
                .name = tag,
                .type_name = switch (tree.nodeTag(type_node)) {
                    .identifier, .field_access => tree.getNodeSource(type_node),
                    else => "struct",
                },
                .fields = props,
            };
        }
        // No props parameter: nothing to pass.
        return .{ .name = tag, .type_name = "struct", .fields = &.{} };
    }

    pub const TagName = struct { text: []const u8, is_component: bool };

    // What a tag in the document can start with: its components and imports.
    pub fn tagNames(r: *Resolver) ![]const TagName {
        const tree = &r.root.tree;
        var out: std.ArrayList(TagName) = .empty;
        for (tree.rootDecls()) |decl| {
            var buf: [1]Ast.Node.Index = undefined;
            if (tree.fullFnProto(&buf, decl)) |proto| {
                const name = tree.tokenSlice(proto.name_token orelse continue);
                const returns = tree.getNodeSource(proto.ast.return_type.unwrap() orelse continue);
                // `<page />` would be an HTML element.
                if (!isComponent(name) or !std.mem.endsWith(u8, returns, "Component")) continue;
                try out.append(r.arena, .{ .text = name, .is_component = true });
            } else if (tree.fullVarDecl(decl)) |v| {
                const name = tree.tokenSlice(v.ast.mut_token + 1);
                const value = tree.getNodeSource(v.ast.init_node.unwrap() orelse continue);
                const is_import = std.mem.startsWith(u8, value, "@import(") and !std.mem.eql(u8, value, "@import(\"std\")");
                // `const Card = ui.Card;`, unless it's seen to be something else.
                const alias = isComponent(name) and tree.nodeTag(v.ast.init_node.unwrap().?) == .field_access and
                    if (r.lookup(.{ .file = r.root, .node = .root }, name, 0)) |ref| ref.file.tree.nodeTag(ref.node) == .fn_decl else true;
                if (!is_import and !alias) continue;
                try out.append(r.arena, .{ .text = name, .is_component = !is_import });
            }
        }
        return out.items;
    }

    fn fieldsOf(r: *Resolver, type_ref: Ref) ?[]const Field {
        const ref = r.resolve(type_ref, 0) orelse return null;
        const tree = &ref.file.tree;
        var buf: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buf, ref.node) orelse return null;
        if (tree.tokenTag(container.ast.main_token) != .keyword_struct) return null;

        var out: std.ArrayList(Field) = .empty;
        for (container.ast.members) |member| {
            const f = tree.fullContainerField(member) orelse continue;
            if (f.ast.tuple_like) return null;
            out.append(r.arena, .{
                .name = tree.tokenSlice(f.ast.main_token),
                .type = if (f.ast.type_expr.unwrap()) |t| tree.getNodeSource(t) else "",
                .default = if (f.ast.value_expr.unwrap()) |v| tree.getNodeSource(v) else null,
                .doc = docComment(r.arena, tree, f.firstToken()) catch "",
            }) catch return null;
        }
        return out.items;
    }

    // The declaration `name` in the container (file or struct) `scope`, followed
    // through aliases (`const Card = ui.Card;`) to a function or container.
    fn lookup(r: *Resolver, scope: Ref, name: []const u8, depth: u8) ?Ref {
        const tree = &scope.file.tree;
        var buf: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buf, scope.node) orelse return null;
        for (container.ast.members) |member| {
            switch (tree.nodeTag(member)) {
                .fn_decl, .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {
                    var pbuf: [1]Ast.Node.Index = undefined;
                    const proto = tree.fullFnProto(&pbuf, member) orelse continue;
                    const tok = proto.name_token orelse continue;
                    if (std.mem.eql(u8, tree.tokenSlice(tok), name)) return .{ .file = scope.file, .node = member };
                },
                else => {
                    const v = tree.fullVarDecl(member) orelse continue;
                    if (!std.mem.eql(u8, tree.tokenSlice(v.ast.mut_token + 1), name)) continue;
                    const init_node = v.ast.init_node.unwrap() orelse return null;
                    return r.resolve(.{ .file = scope.file, .node = init_node }, depth + 1);
                },
            }
        }
        return null;
    }

    // The function or container an expression names.
    fn resolve(r: *Resolver, ref: Ref, depth: u8) ?Ref {
        if (depth > 16) return null;
        const tree = &ref.file.tree;
        return switch (tree.nodeTag(ref.node)) {
            .identifier => r.lookup(.{ .file = ref.file, .node = .root }, tree.tokenSlice(tree.nodeMainToken(ref.node)), depth + 1),
            .field_access => {
                const lhs, const name_tok = tree.nodeData(ref.node).node_and_token;
                const scope = r.resolve(.{ .file = ref.file, .node = lhs }, depth + 1) orelse return null;
                return r.lookup(scope, tree.tokenSlice(name_tok), depth + 1);
            },
            .grouped_expression => r.resolve(.{ .file = ref.file, .node = tree.nodeData(ref.node).node_and_token[0] }, depth + 1),
            .builtin_call_two, .builtin_call_two_comma => {
                const builtin = tree.tokenSlice(tree.nodeMainToken(ref.node));
                if (std.mem.eql(u8, builtin, "@This")) return .{ .file = ref.file, .node = .root };
                if (!std.mem.eql(u8, builtin, "@import")) return null;
                var buf: [2]Ast.Node.Index = undefined;
                const args = tree.builtinCallParams(&buf, ref.node) orelse return null;
                if (args.len != 1 or tree.nodeTag(args[0]) != .string_literal) return null;
                const lit = tree.tokenSlice(tree.nodeMainToken(args[0]));
                const rel = lit[1 .. lit.len - 1];
                const path = if (std.mem.endsWith(u8, rel, ".zx") or std.mem.endsWith(u8, rel, ".zig")) blk: {
                    const dir = std.Io.Dir.path.dirnamePosix(ref.file.path) orelse return null;
                    break :blk std.Io.Dir.path.resolveAllocPosix(r.arena, &.{ dir, rel }) catch return null;
                } else r.reader.modulePath(rel) orelse return null;
                const f = r.file(path) orelse return null;
                return .{ .file = f, .node = .root };
            },
            .fn_decl => ref,
            else => if (isContainer(tree, ref.node)) ref else null,
        };
    }
};

fn isContainer(tree: *const Ast, node: Ast.Node.Index) bool {
    var buf: [2]Ast.Node.Index = undefined;
    return tree.fullContainerDecl(&buf, node) != null;
}

const ParamKind = enum { allocator, io, hooks, children, props };

// As `Component.Fn.Signature.of` sorts them, from the type's text.
fn paramKind(type_text: []const u8) ParamKind {
    const t = std.mem.trim(u8, type_text, " \t\r\n");
    if (std.mem.endsWith(u8, t, "Allocator")) return .allocator;
    if (std.mem.eql(u8, t, "std.Io") or std.mem.eql(u8, t, "Io")) return .io;
    if (std.mem.endsWith(u8, t, "Hooks")) return .hooks;
    if (std.mem.eql(u8, t, "zx.Component") or std.mem.eql(u8, t, "Component")) return .children;
    return .props;
}

fn docComment(arena: std.mem.Allocator, tree: *const Ast, first: Ast.TokenIndex) ![]const u8 {
    var start = first;
    while (start > 0 and tree.tokenTag(start - 1) == .doc_comment) start -= 1;
    var out: std.ArrayList(u8) = .empty;
    var tok = start;
    while (tok < first) : (tok += 1) {
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, std.mem.trim(u8, tree.tokenSlice(tok)[3..], " \t\r"));
    }
    return out.items;
}

// What `cmp` finds at compile time: a required prop left out and an attribute that is no prop.
pub fn check(arena: std.mem.Allocator, r: *Resolver, tree: *const Parse) ![]const Diagnostic {
    if (tree.errors.len > 0) return &.{};
    var out: std.ArrayList(Diagnostic) = .empty;
    for (tree.elements) |element| {
        const name = tree.text(element.name);
        if (!isComponent(name)) continue;
        const c = r.component(name) orelse continue;

        for (element.attributes) |attribute| {
            if (attribute.kind != .regular and attribute.kind != .shorthand) continue;
            const prop = tree.text(attribute.name);
            if (c.field(prop) != null or std.mem.eql(u8, prop, "key") or std.mem.eql(u8, prop, "children")) continue;
            try out.append(arena, diagnostic(tree, attribute.name, .err, try arena.print("`{s}` has no prop `{s}`", .{ name, prop })));
        }
        for (c.fields) |f| {
            if (f.default != null or isGiven(tree, element, f.name)) continue;
            try out.append(arena, diagnostic(tree, element.name, .err, try arena.print("missing required prop `{s}: {s}` of `{s}`", .{ f.name, f.type, name })));
        }
    }
    return out.items;
}

fn isGiven(tree: *const Parse, element: *const Parse.Element, prop: []const u8) bool {
    if (element.children.len > 0 and std.mem.eql(u8, prop, "children")) return true;
    for (element.attributes) |attribute| {
        // A spread may carry any prop.
        if (attribute.kind == .spread) return true;
        if (!attribute.kind.isBuiltin() and std.mem.eql(u8, tree.text(attribute.name), prop)) return true;
    }
    return false;
}

pub const PropAt = struct { component: Component, field: Field, span: Parse.Span };

// The prop whose attribute name is at `offset`.
pub fn propAt(r: *Resolver, tree: *const Parse, offset: u32) ?PropAt {
    const element = tree.elementAt(offset) orelse return null;
    const tag = tree.text(element.name);
    if (!isComponent(tag)) return null;
    for (element.attributes) |attribute| {
        if (attribute.kind != .regular or !attribute.name.touches(offset)) continue;
        const c = r.component(tag) orelse return null;
        const f = c.field(tree.text(attribute.name)) orelse return null;
        return .{ .component = c, .field = f, .span = attribute.name };
    }
    return null;
}

fn diagnostic(tree: *const Parse, span: Parse.Span, severity: lang.Ast.check.Severity, message: []const u8) Diagnostic {
    const start = tree.position(span.start);
    const end = tree.position(span.end);
    return .{
        .message = message,
        .start_line = start.line,
        .start_column = start.column,
        .end_line = end.line,
        .end_column = end.column,
        .severity = severity,
    };
}
