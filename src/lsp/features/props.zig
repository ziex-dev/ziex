//! Component props read from source, for prop completion, hover and the checks
//! `prp.coerce` makes at compile time (a missing required prop), without a build.
//! `.zx` files are read through `text.zlsView`, which keeps offsets 1:1 and parses as Zig.
const std = @import("std");
const lang = @import("lang");
const text = @import("../text.zig");

const Ast = std.zig.Ast;
const Parse = lang.Parse;
const NodeKind = Parse.NodeKind;
const Diagnostic = lang.Ast.check.Diagnostic;
const TsNode = @typeInfo(@TypeOf(std.meta.Child(@FieldType(Parse, "tree")).rootNode)).@"fn".return_type.?;

pub const Field = struct {
    name: []const u8,
    type: []const u8,
    default: ?[]const u8,
    doc: []const u8,
};

pub const Component = struct {
    name: []const u8,
    /// `CardProps`, or `struct` when declared inline.
    type_name: []const u8,
    fields: []const Field,

    pub fn field(c: Component, name: []const u8) ?Field {
        for (c.fields) |f| if (std.mem.eql(u8, f.name, name)) return f;
        return null;
    }

    /// `name: type = default` and its doc comment, as hover markdown.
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

/// Reads an `@import`ed file by absolute path: open editor buffers first, then disk.
pub const Reader = struct {
    ctx: *anyopaque = undefined,
    readFn: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, path: []const u8) ?[]const u8 = null,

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

/// Resolves component tags to their props. Holds parsed files for one request.
pub const Resolver = struct {
    arena: std.mem.Allocator,
    reader: Reader,
    files: std.StringHashMapUnmanaged(*const File) = .empty,
    root: *const File,

    /// `source` is the document (`.zx` or `.zig`) at `path`, which may be empty.
    pub fn init(arena: std.mem.Allocator, path: []const u8, source: []const u8, reader: Reader) !Resolver {
        var r: Resolver = .{ .arena = arena, .reader = reader, .root = undefined };
        r.root = try r.addFile(path, source);
        return r;
    }

    fn addFile(r: *Resolver, path: []const u8, source: []const u8) !*const File {
        const zig = if (std.mem.endsWith(u8, path, ".zig")) source else try text.zlsView(r.arena, source);
        const f = try r.arena.create(File);
        f.* = .{ .path = path, .tree = try Ast.parse(r.arena, try r.arena.dupeSentinel(u8, zig, 0), .{}) };
        if (path.len > 0) try r.files.put(r.arena, path, f);
        return f;
    }

    fn file(r: *Resolver, path: []const u8) ?*const File {
        if (r.files.get(path)) |f| return f;
        const source = r.reader.read(r.arena, path) orelse return null;
        return r.addFile(path, source) catch null;
    }

    /// The props of the component `tag` (`Card`, `ui.Card`) names in the document;
    /// null when it isn't a function taking a struct of props this can read.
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

    /// The declaration `name` in the container (file or struct) `scope`, followed
    /// through aliases (`const Card = ui.Card;`) to a function or container.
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

    /// The function or container an expression names.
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
                // Modules (`zx`, `std`) need the build graph.
                if (!std.mem.endsWith(u8, rel, ".zx") and !std.mem.endsWith(u8, rel, ".zig")) return null;
                const dir = std.Io.Dir.path.dirnamePosix(ref.file.path) orelse return null;
                const path = std.Io.Dir.path.resolveAllocPosix(r.arena, &.{ dir, rel }) catch return null;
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

// -- Markup --

pub fn isComponentTag(name: []const u8) bool {
    if (name.len == 0 or std.mem.findScalar(u8, name, '-') != null) return false;
    return std.ascii.isUpper(name[0]) or std.mem.findScalar(u8, name, '.') != null;
}

/// The attributes of a start tag or self-closing element.
const Attrs = struct {
    names: []const Attr,
    spread: bool,
};
const Attr = struct { name: []const u8, node: TsNode };

fn tagAttrs(arena: std.mem.Allocator, tag: TsNode, source: []const u8) !Attrs {
    var names: std.ArrayList(Attr) = .empty;
    var spread = false;
    var i: u32 = 0;
    while (i < tag.childCount()) : (i += 1) {
        const child = tag.child(i) orelse continue;
        if (NodeKind.fromNode(child) != .zx_attribute) continue;
        const attr = child.child(0) orelse continue;
        switch (NodeKind.fromNode(attr)) {
            .zx_regular_attribute, .zx_shorthand_attribute => {
                const name_node = attr.childByFieldName("name") orelse continue;
                try names.append(arena, .{ .name = nodeText(name_node, source), .node = name_node });
            },
            .zx_spread_attribute => spread = true,
            else => {},
        }
    }
    return .{ .names = names.items, .spread = spread };
}

/// Props diagnostics for every component element in `source`: a required prop
/// left out (an error, as the build reports it) and an attribute that's no prop
/// (a warning: `coerce` drops it).
pub fn check(arena: std.mem.Allocator, r: *Resolver, source: []const u8) ![]const Diagnostic {
    var parse = try Parse.parse(arena, source, .zx);
    defer parse.deinit(arena);
    var out: std.ArrayList(Diagnostic) = .empty;
    try walk(arena, r, parse.tree.rootNode(), source, &out);
    return out.items;
}

fn walk(arena: std.mem.Allocator, r: *Resolver, node: TsNode, source: []const u8, out: *std.ArrayList(Diagnostic)) !void {
    switch (NodeKind.fromNode(node)) {
        .zx_element => if (childOfKind(node, .zx_start_tag)) |start| {
            try checkElement(arena, r, start, childOfKind(node, .zx_child) != null, source, out);
        },
        .zx_self_closing_element => try checkElement(arena, r, node, false, source, out),
        else => {},
    }
    var i: u32 = 0;
    while (i < node.childCount()) : (i += 1) {
        if (node.child(i)) |child| try walk(arena, r, child, source, out);
    }
}

fn checkElement(
    arena: std.mem.Allocator,
    r: *Resolver,
    tag: TsNode,
    has_children: bool,
    source: []const u8,
    out: *std.ArrayList(Diagnostic),
) !void {
    if (tag.hasError()) return;
    const name_node = tag.childByFieldName("name") orelse return;
    const name = nodeText(name_node, source);
    if (!isComponentTag(name)) return;
    const c = r.component(name) orelse return;
    const attrs = try tagAttrs(arena, tag, source);

    for (attrs.names) |a| {
        if (c.field(a.name) != null) continue;
        try out.append(arena, diagnostic(a.node, .warning, try arena.print("`{s}` has no prop `{s}`", .{ name, a.name })));
    }
    if (attrs.spread) return;
    for (c.fields) |f| {
        if (f.default != null) continue;
        if (has_children and std.mem.eql(u8, f.name, "children")) continue;
        const given = for (attrs.names) |a| {
            if (std.mem.eql(u8, a.name, f.name)) break true;
        } else false;
        if (given) continue;
        try out.append(arena, diagnostic(name_node, .err, try arena.print("missing required prop `{s}: {s}` of `{s}`", .{ f.name, f.type, name })));
    }
}

/// The prop whose attribute name is at `offset`, for hover.
pub const PropAt = struct { component: Component, field: Field, start: u32, end: u32 };

pub fn propAt(arena: std.mem.Allocator, r: *Resolver, source: []const u8, offset: u32) ?PropAt {
    var parse = Parse.parse(arena, source, .zx) catch return null;
    defer parse.deinit(arena);
    const node = parse.tree.rootNode().descendantForByteRange(offset, offset) orelse return null;
    if (NodeKind.fromNode(node) != .zx_attribute_name) return null;
    var tag = node.parent();
    while (tag) |t| : (tag = t.parent()) switch (NodeKind.fromNode(t)) {
        .zx_start_tag, .zx_self_closing_element => break,
        else => {},
    };
    const t = tag orelse return null;
    const name_node = t.childByFieldName("name") orelse return null;
    const tag_name = nodeText(name_node, source);
    if (!isComponentTag(tag_name)) return null;
    const c = r.component(tag_name) orelse return null;
    const f = c.field(nodeText(node, source)) orelse return null;
    return .{ .component = c, .field = f, .start = node.startByte(), .end = node.endByte() };
}

fn diagnostic(node: TsNode, severity: lang.Ast.check.Severity, message: []const u8) Diagnostic {
    const s = node.startPoint();
    const e = node.endPoint();
    return .{
        .message = message,
        .start_line = s.row,
        .start_column = s.column,
        .end_line = e.row,
        .end_column = e.column,
        .severity = severity,
    };
}

fn childOfKind(node: TsNode, kind: NodeKind) ?TsNode {
    var i: u32 = 0;
    while (i < node.childCount()) : (i += 1) {
        const child = node.child(i) orelse continue;
        if (NodeKind.fromNode(child) == kind) return child;
    }
    return null;
}

fn nodeText(node: TsNode, source: []const u8) []const u8 {
    const start = node.startByte();
    const end = node.endByte();
    if (start < end and end <= source.len) return source[start..end];
    return "";
}
