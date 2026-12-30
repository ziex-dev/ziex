const Transpile = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Node = std.zig.Ast.Node;
const TokenIndex = std.zig.Ast.TokenIndex;

const sourcemap = @import("sourcemap.zig");
const Parse = @import("Parse.zig");

const Span = Parse.Span;
const Code = Parse.Code;
const Block = Parse.Block;
const Element = Parse.Element;
const Child = Parse.Child;
const Attribute = Parse.Attribute;

arena: Allocator,
tree: *const Parse,
out: std.ArrayList(u8) = .empty,
map: ?sourcemap.Builder,
// Where the last mapping was added in `out`.
mapped: struct { len: usize = 0, line: i32 = 0, column: i32 = 0 } = .{},
path: ?[]const u8,
// Every function, to tell where `@src()` is allowed and which names are taken.
functions: []const Span,
in_function: bool = false,
// In spaces.
indent: usize = 0,
loop_count: u32 = 0,
// The builder variable of the current function.
zx: []const u8 = "_zx",
// Whether the builder is already declared around the current markup.
has_builder: bool = false,
outer_paren: ?u32 = null,
client_components: std.ArrayList(ClientComponentMetadata) = .empty,

const Error = Allocator.Error;

pub const Options = struct {
    sourcemap: bool = false,
    // Relative to the working directory.
    path: ?[]const u8 = null,
};

pub const Result = struct {
    source: [:0]const u8,
    sourcemap: ?sourcemap.SourceMap,
    client_components: []const ClientComponentMetadata,
};

pub const ClientComponentMetadata = struct {
    pub const Type = enum { client };

    type: Type,
    name: []const u8,
    path: []const u8,
    id: []const u8,

    fn init(arena: Allocator, name: []const u8, path: []const u8, index: usize) !ClientComponentMetadata {
        const key = try arena.print("{s}{s}{d}", .{ name, path, index });
        var digest: [std.crypto.hash.Md5.digest_length]u8 = undefined;
        std.crypto.hash.Md5.hash(key, &digest, .{});
        return .{
            .type = .client,
            .name = name,
            .path = path,
            .id = try arena.print("c{x}", .{digest[0..3]}),
        };
    }
};

pub fn transpile(arena: Allocator, tree: *const Parse, options: Options) !Result {
    var functions: std.ArrayList(Span) = .empty;
    for (tree.codes) |code| {
        for (code.ast.nodes.items(.tag), 0..) |tag, i| {
            if (tag == .fn_decl) try functions.append(arena, code.nodeSpan(@fromBackingInt(@intCast(i))));
        }
    }

    var self: Transpile = .{
        .arena = arena,
        .tree = tree,
        .map = if (options.sourcemap) .init(arena) else null,
        .path = options.path,
        .functions = functions.items,
    };
    try self.writeCode(tree.root);

    if (self.map) |*map| map.source = options.path orelse "";
    return .{
        .source = try self.out.toOwnedSliceSentinel(arena, 0),
        .sourcemap = if (self.map) |*map| try map.build() else null,
        .client_components = self.client_components.items,
    };
}

fn write(self: *Transpile, bytes: []const u8) Error!void {
    try self.out.appendSlice(self.arena, bytes);
}

fn print(self: *Transpile, comptime fmt: []const u8, args: anytype) Error!void {
    try self.out.print(self.arena, fmt, args);
}

fn writeMapped(self: *Transpile, bytes: []const u8, offset: u32) Error!void {
    if (bytes.len > 0) try self.addMapping(offset);
    try self.write(bytes);
}

fn printMapped(self: *Transpile, comptime fmt: []const u8, args: anytype, offset: u32) Error!void {
    try self.addMapping(offset);
    try self.print(fmt, args);
}

fn addMapping(self: *Transpile, offset: u32) Error!void {
    const map = if (self.map) |*map| map else return;
    for (self.out.items[self.mapped.len..]) |c| {
        self.mapped.column += 1;
        if (c == '\n') {
            self.mapped.line += 1;
            self.mapped.column = 0;
        }
    }
    self.mapped.len = self.out.items.len;
    const source = self.tree.position(offset);
    try map.addMapping(.{
        .generated_line = self.mapped.line,
        .generated_column = self.mapped.column,
        .source_line = @intCast(source.line),
        .source_column = @intCast(source.column),
    });
}

fn writeSpan(self: *Transpile, span: Span) Error!void {
    try self.writeMapped(self.tree.text(span), span.start);
}

fn writeIndent(self: *Transpile) Error!void {
    try self.out.appendNTimes(self.arena, ' ', self.indent);
}

// Starts the lines between two braces, for `closeLines`.
fn openLines(self: *Transpile) Error!usize {
    try self.write("\n");
    self.indent += 4;
    return self.out.items.len;
}

// Without any lines, the braces stay together.
fn closeLines(self: *Transpile, body: usize) Error!void {
    self.indent -= 4;
    if (self.out.items.len == body) self.out.items.len -= 1 else try self.writeIndent();
}

// Of the line being written, which copied Zig may have started.
fn lineIndent(self: *const Transpile) usize {
    const start = if (std.mem.findScalarLast(u8, self.out.items, '\n')) |newline| newline + 1 else 0;
    var indent: usize = 0;
    for (self.out.items[start..]) |c| switch (c) {
        ' ' => indent += 1,
        '\t' => indent += 4,
        else => break,
    };
    return indent;
}

fn writeCode(self: *Transpile, code: *const Code) Error!void {
    if (code != self.tree.root) if (code.expr()) |node| return self.writeNode(code, node);
    try self.writeTokens(code, code.start, 0, @intCast(code.ast.tokens.len - 1));
}

fn writeNode(self: *Transpile, code: *const Code, node: Node.Index) Error!void {
    const first = code.ast.firstToken(node);
    try self.writeTokens(code, code.tokenSpan(first).start, first, code.ast.lastToken(node));
}

// Copies the Zig from `start` through `last`, transpiling the markup in it.
fn writeTokens(self: *Transpile, code: *const Code, start: u32, first: TokenIndex, last: TokenIndex) Error!void {
    var end = start;
    var token = first;
    while (token <= last) {
        const span = code.tokenSpan(token);
        try self.writeSpan(.{ .start = end, .end = span.start });
        const next = next: {
            switch (code.ast.tokenTag(token)) {
                .identifier => if (code.blockAt(token)) |block| {
                    // `else(<p />)` loses the parenthesis that sets it apart.
                    const is_joined = span.start == end and token > first and std.ascii.isAlphabetic(self.out.getLast());
                    if (is_joined) try self.out.append(self.arena, ' ');
                    try self.writeBlock(block);
                    break :next token + 1;
                },
                .keyword_return => if (try self.writeReturn(code, token)) |next| break :next next,
                .string_literal => if (importedModule(code, token)) |module| {
                    try self.printMapped("\"{s}.zig\"", .{module}, span.start);
                    break :next token + 1;
                },
                else => {},
            }
            try self.writeSpan(span);
            break :next token + 1;
        };
        end = code.tokenSpan(next - 1).end;
        token = next;
    }
}

// `foo` for the string in `@import("foo.zx")`.
fn importedModule(code: *const Code, string: TokenIndex) ?[]const u8 {
    if (string < 2 or !std.mem.eql(u8, code.ast.tokenSlice(string - 2), "@import")) return null;
    const path = std.mem.trim(u8, code.ast.tokenSlice(string), "\"");
    for ([_][]const u8{ ".zx", ".mdzx", ".md" }) |extension| {
        if (std.mem.endsWith(u8, path, extension)) return path[0 .. path.len - extension.len];
    }
    return null;
}

// `return (<…>)` as a statement has room to declare the builder in front of it.
// Returns the token after it, or null when it is anything else.
fn writeReturn(self: *Transpile, code: *const Code, token: TokenIndex) Error!?TokenIndex {
    const ast = &code.ast;
    if (token == 0) return null;
    switch (ast.tokenTag(token - 1)) {
        .semicolon, .l_brace, .r_brace => {},
        else => return null,
    }

    var at = token + 1;
    while (ast.tokenTag(at) == .l_paren) at += 1;
    const block = code.blockAt(at) orelse return null;
    const paren_count = at - token - 1;
    for (0..paren_count) |_| {
        at += 1;
        if (ast.tokenTag(at) != .r_paren) return null;
    }
    if (ast.tokenTag(at + 1) != .semicolon) return null;

    const outer = .{ self.has_builder, self.zx, self.in_function, self.indent };
    defer {
        self.has_builder, self.zx, self.in_function, self.indent = outer;
    }
    self.indent = self.lineIndent();
    try self.enterMarkup(block.span.start);
    try self.writeBuilder(block.element);
    try self.writeIndent();
    try self.writeSpan(code.tokenSpan(token));
    try self.write(" ");
    if (paren_count > 0) self.outer_paren = code.tokenSpan(token + 1).start;
    try self.writeElement(block.element, false);
    return at + 1;
}

// Declares the builder for `element` and everything in it.
fn writeBuilder(self: *Transpile, element: *const Element) Error!void {
    try self.print("var {s} = @import(\"zx\").x.", .{self.zx});
    if (self.attributeNamed(element, "allocator")) |allocator| {
        try self.write("allocInit(");
        try self.writeValue(allocator);
        try self.write(", ");
    } else try self.write("init(");
    try self.write(if (self.in_function) ".{ .src = @src() });\n" else ".{});\n");
    self.has_builder = true;
}

// Settles the builder's name and whether `@src()` works for markup at `offset`.
fn enterMarkup(self: *Transpile, offset: u32) Error!void {
    var function: ?Span = null;
    for (self.functions) |span| {
        if (!span.contains(offset)) continue;
        if (function == null or span.len() < function.?.len()) function = span;
    }
    self.in_function = function != null;
    self.zx = "_zx";
    if (std.mem.find(u8, self.tree.source, "_zx") == null) return;

    var taken: std.ArrayList([]const u8) = .empty;
    for (self.tree.codes) |code| {
        for (code.ast.tokens.items(.tag), 0..) |tag, i| {
            if (tag != .identifier) continue;
            const name = code.ast.tokenSlice(@intCast(i));
            if (!std.mem.startsWith(u8, std.mem.trimStart(u8, name, "_"), "zx")) continue;
            const at = code.start + code.ast.tokenStart(@intCast(i));
            const is_local = if (function) |span| span.contains(at) else false;
            if (is_local or self.isModuleScope(at)) try taken.append(self.arena, name);
        }
    }
    var n: u32 = 0;
    while (isTaken(self.zx, taken.items)) {
        n += 1;
        self.zx = try self.arena.print("_zx{d}", .{n});
    }
}

fn isModuleScope(self: *const Transpile, offset: u32) bool {
    for (self.functions) |span| {
        if (span.contains(offset)) return false;
    }
    return true;
}

// Generated names are `zx`, `zx_…` and `_zx_…`.
fn isTaken(zx: []const u8, taken: []const []const u8) bool {
    for (taken) |name| {
        for ([_][]const u8{ name, name[1..] }) |candidate| {
            if (!std.mem.startsWith(u8, candidate, zx)) continue;
            if (candidate.len == zx.len or candidate[zx.len] == '_') return true;
        }
    }
    return false;
}

fn nextLoop(self: *Transpile) u32 {
    defer self.loop_count += 1;
    return self.loop_count;
}

fn writeBlock(self: *Transpile, block: *const Block) Error!void {
    const outer_indent = self.indent;
    defer self.indent = outer_indent;
    self.indent = self.lineIndent();
    if (self.has_builder) return self.writeElement(block.element, false);

    try self.enterMarkup(block.span.start);
    const n = self.nextLoop();
    try self.print("{s}_ele_blk_{d}: {{\n", .{ self.zx, n });
    self.indent += 4;
    try self.writeIndent();
    try self.writeBuilder(block.element);
    try self.writeIndent();
    try self.print("break :{s}_ele_blk_{d} ", .{ self.zx, n });
    try self.writeElement(block.element, false);
    self.has_builder = false;
    try self.write(";\n");
    self.indent -= 4;
    try self.writeIndent();
    try self.write("}");
}

fn writeElement(self: *Transpile, element: *const Element, in_pre: bool) Error!void {
    const name = self.tree.text(element.name);
    if (isComponent(name)) return self.writeComponent(element, name);

    const is_custom = std.mem.findScalar(u8, name, '-') != null;
    const tag = if (element.kind == .fragment) "fragment" else if (is_custom) "custom" else name;
    try self.writeCall("ele", element);
    try self.writeTag(element, ".", tag);

    try self.writeIndent();
    try self.write(".{");
    const body = try self.openLines();
    if (is_custom) {
        try self.writeIndent();
        try self.print(".custom_tag = \"{s}\",\n", .{name});
    }
    try self.writeAttributes(element);
    try self.writeChildren(element, element.kind != .fragment and (in_pre or std.mem.eql(u8, name, "pre")));
    try self.closeLines(body);
    try self.write("},\n");
    try self.endCall(element);
}

// `_zx.method(`, mapped to the element, or to the extra paren of `return ((<…>))`.
// Compile errors in the call are reported at its paren.
fn writeCall(self: *Transpile, method: []const u8, element: *const Element) Error!void {
    try self.print("{s}.{s}", .{ self.zx, method });
    try self.addMapping(self.outer_paren orelse element.span.start);
    self.outer_paren = null;
    try self.write("(\n");
    self.indent += 4;
}

// Mapped to both tags, so that either leads to the generated name.
fn writeTag(self: *Transpile, element: *const Element, prefix: []const u8, name: []const u8) Error!void {
    const close = if (element.close) |close| close.span.start else element.span.end;
    try self.writeIndent();
    if (prefix.len > 0) {
        try self.addMapping(close);
        try self.writeMapped(prefix, element.name.start);
    }
    try self.addMapping(close);
    try self.writeMapped(name, element.name.start);
    try self.writeMapped(",\n", close);
}

fn endCall(self: *Transpile, element: *const Element) Error!void {
    self.indent -= 4;
    try self.writeIndent();
    try self.writeMapped(")", element.span.end);
}

fn isComponent(name: []const u8) bool {
    return name.len > 0 and (std.ascii.isUpper(name[0]) or std.mem.findScalar(u8, name, '.') != null);
}

fn writeComponent(self: *Transpile, element: *const Element, name: []const u8) Error!void {
    const display_name = if (std.mem.findScalarLast(u8, name, '.')) |dot| name[dot + 1 ..] else name;
    const is_client = self.attributeNamed(element, "client") != null;
    const is_async = self.attributeNamed(element, "async") != null or self.attributeNamed(element, "fallback") != null;

    try self.writeCall(if (is_async) "cmpAsync" else "cmp", element);
    try self.writeTag(element, "", name);
    try self.writeIndent();
    try self.print(".{{ .src = @src(), .name = \"{s}\"", .{display_name});
    if (is_client) {
        const path = self.path orelse "unknown.zig";
        const component: ClientComponentMetadata = try .init(
            self.arena,
            name,
            if (std.mem.cutSuffix(u8, path, ".zx")) |base| try self.arena.print("{s}.zig", .{base}) else path,
            self.client_components.items.len,
        );
        try self.client_components.append(self.arena, component);
        try self.print(", .client = .{{ .name = \"{s}\", .id = \"{s}\" }}", .{ display_name, component.id });
    }
    for ([_][]const u8{ "caching", "escaping" }) |builtin| if (self.attributeNamed(element, builtin)) |attribute| {
        try self.write(", ");
        try self.writeBuiltin(attribute);
    };
    try self.write(" },\n");

    if (is_async) {
        try self.writeIndent();
        try self.write(".{ ");
        var is_first = true;
        for ([_][]const u8{ "async", "fallback" }) |builtin| if (self.attributeNamed(element, builtin)) |attribute| {
            if (!is_first) try self.write(", ");
            is_first = false;
            try self.writeBuiltin(attribute);
        };
        try self.write(" },\n");
    }

    try self.writeIndent();
    try self.writeProps(element, if (is_client) &.{} else element.children);
    try self.write(",\n");
    try self.endCall(element);
}

// `.name = value`
fn writeBuiltin(self: *Transpile, attribute: Attribute) Error!void {
    const name = self.builtinName(attribute);
    try self.write(".");
    try self.writeMapped(name, attribute.name.start);
    try self.write(" = ");
    if (std.mem.eql(u8, name, "fallback")) {
        try self.print("{s}.ptr(", .{self.zx});
        try self.writeValue(attribute);
        try self.write(")");
    } else if (std.mem.eql(u8, name, "caching")) {
        try self.write("comptime .tag(");
        try self.writeValue(attribute);
        try self.write(")");
    } else try self.writeValue(attribute);
}

// The props struct; merged at compile time when there are spreads.
fn writeProps(self: *Transpile, element: *const Element, children: []const Child) Error!void {
    var spread_count: usize = 0;
    var prop_count: usize = 0;
    for (element.attributes) |attribute| {
        if (attribute.kind == .spread) spread_count += 1 else if (!attribute.kind.isBuiltin()) prop_count += 1;
    }
    const has_children = for (children) |child| {
        if (self.isRendered(child, false)) break true;
    } else false;
    const has_props = prop_count > 0 or has_children;

    const is_merged = spread_count > 1 or (spread_count == 1 and has_props);
    if (is_merged) try self.print("{s}.propsM(", .{self.zx});
    var is_first = true;
    for (element.attributes) |attribute| {
        if (attribute.kind != .spread) continue;
        if (!is_first) try self.write(", ");
        is_first = false;
        try self.writeValue(attribute);
    }
    if (spread_count == 0 or has_props) {
        if (spread_count > 0) try self.write(", ");
        try self.write(".{");
        // As the tag has them: on one line or on their own.
        const is_multiline = std.mem.findScalar(u8, self.tree.text(element.openTag()), '\n') != null;
        if (is_multiline) self.indent += 4;
        is_first = true;
        for (element.attributes) |attribute| {
            if (attribute.kind == .spread or attribute.kind.isBuiltin()) continue;
            try self.separateProp(is_first, is_multiline);
            is_first = false;
            try self.write(".");
            try self.writeSpan(attribute.name);
            try self.write(" = ");
            try self.writeValue(attribute);
        }
        if (has_children) {
            try self.separateProp(is_first, is_multiline);
            is_first = false;
            try self.write(".children = ");
            try self.writeChildrenProp(children);
        }
        if (is_multiline) self.indent -= 4;
        if (!is_first) {
            try self.write(if (is_multiline) ",\n" else " ");
            if (is_multiline) try self.writeIndent();
        }
        try self.write("}");
    }
    if (is_merged) try self.write(")");
}

fn separateProp(self: *Transpile, is_first: bool, is_multiline: bool) Error!void {
    if (!is_first) try self.write(",");
    try self.write(if (is_multiline) "\n" else " ");
    if (is_multiline) try self.writeIndent();
}

fn writeChildrenProp(self: *Transpile, children: []const Child) Error!void {
    var count: usize = 0;
    for (children) |child| count += @intFromBool(child != .comment);
    if (count > 1) {
        try self.print("{0s}.ele(.fragment, .{{ .children = {0s}.chs(.{{\n", .{self.zx});
        self.indent += 4;
    }
    for (children) |child| {
        if (!self.isRendered(child, false)) continue;
        if (count > 1) try self.writeIndent();
        try self.writeChild(child, false, true);
        if (count > 1) try self.write(",\n");
    }
    if (count > 1) {
        self.indent -= 4;
        try self.writeIndent();
        try self.write("}) })");
    }
}

fn writeAttributes(self: *Transpile, element: *const Element) Error!void {
    var has_spread = false;
    var has_attributes = false;
    for (element.attributes) |attribute| {
        if (attribute.kind == .spread) has_spread = true;
        if (!attribute.kind.isBuiltin()) {
            has_attributes = true;
            continue;
        }
        if (self.isNamed(attribute, "client")) continue;
        try self.writeIndent();
        try self.writeBuiltin(attribute);
        try self.write(",\n");
    }
    if (!has_attributes) return;

    try self.writeIndent();
    try self.print(".attributes = {s}.{s}(.{{\n", .{ self.zx, if (has_spread) "attrsM" else "attrs" });
    self.indent += 4;
    for (element.attributes) |attribute| {
        if (attribute.kind.isBuiltin()) continue;
        try self.writeIndent();
        if (attribute.kind == .spread) {
            try self.print("{s}.attrSpr(", .{self.zx});
            try self.writeValue(attribute);
        } else if (attribute.value == .template) {
            const template = attribute.value.template;
            try self.print("{s}.attrf(\"", .{self.zx});
            try self.writeAttributeName(attribute);
            try self.write("\", ");
            try self.writeFormat(template);
            try self.write(", .{");
            const body = try self.openLines();
            for (template.parts) |part| {
                if (part != .expr) continue;
                try self.writeIndent();
                try self.print("{s}.attrv(", .{self.zx});
                try self.writeCode(part.expr.code);
                try self.write("),\n");
            }
            try self.closeLines(body);
            try self.write("}");
        } else {
            try self.print("{s}.attr({s}, \"", .{ self.zx, if (self.in_function) "@src()" else "null" });
            try self.writeAttributeName(attribute);
            try self.write("\", ");
            try self.writeValue(attribute);
        }
        try self.write("),\n");
    }
    self.indent -= 4;
    try self.writeIndent();
    try self.write("}),\n");
}

// `data-name` for the shorthand `{@"data-name"}`.
fn writeAttributeName(self: *Transpile, attribute: Attribute) Error!void {
    const name = self.tree.text(attribute.name);
    const is_quoted = std.mem.startsWith(u8, name, "@\"");
    try self.writeMapped(if (is_quoted) name[2 .. name.len - 1] else name, attribute.name.start);
}

fn writeValue(self: *Transpile, attribute: Attribute) Error!void {
    switch (attribute.value) {
        .none => try self.writeMapped("\"\"", attribute.span.start),
        .expr => |expr| try self.writeCode(expr.code),
        .string => |span| {
            const string = self.tree.text(span);
            try self.addMapping(span.start);
            try self.write("\"");
            try self.writeQuoted(string[1..@max(1, string.len - 1)], .keep);
            try self.write("\"");
        },
        .template => |template| {
            try self.print("{s}.propf(", .{self.zx});
            try self.writeFormat(template);
            try self.write(", .{");
            var expr_count: usize = 0;
            for (template.parts) |part| expr_count += @intFromBool(part == .expr);
            const padding = if (expr_count > 1) " " else "";
            var separator: []const u8 = padding;
            for (template.parts) |part| {
                if (part != .expr) continue;
                try self.print("{s}{s}.propv(", .{ separator, self.zx });
                try self.writeCode(part.expr.code);
                try self.write(")");
                separator = ", ";
            }
            try self.print("{s}}})", .{padding});
        },
    }
}

// The body of a string literal; `escapes` in Zig's own syntax are kept or taken literally.
fn writeQuoted(self: *Transpile, string: []const u8, escapes: enum { keep, literal }) Error!void {
    for (string) |c| switch (c) {
        '"' => try self.write("\\\""),
        '\n' => try self.write("\\n"),
        '\r' => try self.write("\\r"),
        '\t' => try self.write("\\t"),
        '\\' => try self.write(if (escapes == .keep) "\\" else "\\\\"),
        else => try self.out.append(self.arena, c),
    };
}

fn writeFormat(self: *Transpile, template: Parse.Template) Error!void {
    try self.write("\"");
    for (template.parts) |part| switch (part) {
        .text => |span| try self.writeQuoted(self.tree.text(span), .keep),
        .expr => try self.write("{s}"),
    };
    try self.write("\"");
}

fn attributeNamed(self: *const Transpile, element: *const Element, builtin: []const u8) ?Attribute {
    for (element.attributes) |attribute| {
        if (self.isNamed(attribute, builtin)) return attribute;
    }
    return null;
}

fn isNamed(self: *const Transpile, attribute: Attribute, builtin: []const u8) bool {
    return attribute.kind.isBuiltin() and std.mem.eql(u8, self.builtinName(attribute), builtin);
}

fn builtinName(self: *const Transpile, attribute: Attribute) []const u8 {
    return std.mem.trimStart(u8, self.tree.text(attribute.name), "@");
}

fn writeChildren(self: *Transpile, element: *const Element, in_pre: bool) Error!void {
    const last = for (0..element.children.len) |i| {
        const at = element.children.len - 1 - i;
        if (element.children[at] != .comment) break at;
    } else return;

    try self.writeIndent();
    try self.print(".children = {s}.chs(.{{", .{self.zx});
    const body = try self.openLines();
    for (element.children, 0..) |child, i| {
        if (!self.isRendered(child, in_pre)) continue;
        try self.writeIndent();
        try self.writeChild(child, in_pre, i == last);
        try self.write(",\n");
    }
    try self.closeLines(body);
    try self.write("}),\n");
}

fn isRendered(self: *const Transpile, child: Child, in_pre: bool) bool {
    return switch (child) {
        .comment => false,
        .text => |span| in_pre or normalizeText(self.tree.source, span.start, span.end) != null,
        .element, .expr => true,
    };
}

fn writeChild(self: *Transpile, child: Child, in_pre: bool, is_last: bool) Error!void {
    switch (child) {
        .comment => {},
        .element => |element| try self.writeElement(element, in_pre),
        .expr => |expr| if (expr.code.expr()) |node|
            try self.writeChildNode(expr.code, node)
        else
            try self.writeWrapped("expr", expr.code, null),
        .text => |span| {
            const normalized: NormalizedText = if (in_pre)
                .{ .text = self.tree.text(span) }
            else
                normalizeText(self.tree.source, span.start, span.end) orelse return;
            try self.printMapped("{s}.txt(\"", .{self.zx}, span.start);
            if (normalized.leading_space) try self.write(" ");
            try self.writeQuoted(normalized.text, .literal);
            if (in_pre and !is_last) try self.write("\\n");
            try self.write("\")");
        },
    }
}

// `_zx.method(node)`, or all of `code` when it does not parse.
fn writeWrapped(self: *Transpile, method: []const u8, code: *const Code, node: ?Node.Index) Error!void {
    const start = if (node) |n| code.nodeSpan(n).start else code.start;
    try self.printMapped("{s}.{s}(", .{ self.zx, method }, start);
    if (node) |n| try self.writeNode(code, n) else try self.writeCode(code);
    try self.write(")");
}

fn writeChildNode(self: *Transpile, code: *const Code, node: Node.Index) Error!void {
    if (try self.writeMarkupOrControl(code, node)) return;
    switch (code.ast.nodeTag(node)) {
        .multiline_string_literal => {
            try self.printMapped("{s}.expr(\n", .{self.zx}, code.nodeSpan(node).start);
            self.indent += 4;
            const first, const last = code.ast.nodeData(node).token_and_token;
            for (first..last + 1) |token| {
                try self.writeIndent();
                try self.writeSpan(code.tokenSpan(@intCast(token)));
                try self.write("\n");
            }
            self.indent -= 4;
            try self.writeIndent();
            try self.write(")");
        },
        .grouped_expression => {
            if (!code.hasBlockIn(code.nodeSpan(node))) return self.writeWrapped("expr", code, node);
            try self.write("(");
            try self.writeChildNode(code, code.ast.nodeData(node).node_and_token[0]);
            try self.write(")");
        },
        else => try self.writeWrapped("expr", code, node),
    }
}

fn writeMarkupOrControl(self: *Transpile, code: *const Code, node: Node.Index) Error!bool {
    const ast = &code.ast;
    if (code.blockOf(node)) |block| {
        try self.writeBlock(block);
    } else if (ast.fullIf(node)) |full| {
        try self.writeIf(code, full);
    } else if (ast.fullFor(node)) |full| {
        try self.writeFor(code, full);
    } else if (ast.fullWhile(node)) |full| {
        try self.writeWhile(code, full);
    } else if (ast.fullSwitch(node)) |full| {
        try self.writeSwitch(code, full);
    } else return false;
    return true;
}

fn writeIf(self: *Transpile, code: *const Code, full: std.zig.Ast.full.If) Error!void {
    try self.writeSpan(code.tokenSpan(full.ast.if_token));
    const is_grouped = code.ast.nodeTag(full.ast.cond_expr) == .grouped_expression;
    try self.write(if (is_grouped) " " else " (");
    try self.writeNode(code, full.ast.cond_expr);
    try self.write(if (is_grouped) " " else ") ");
    if (full.payload_token) |token| try self.writePayload(code, token);
    try self.writeBranch(code, full.ast.then_expr);

    try self.write(" else ");
    const else_expr = full.ast.else_expr.unwrap() orelse return self.print("{s}.ele(.fragment, .{{}})", .{self.zx});
    if (full.error_token) |token| try self.writePayload(code, token);
    try self.writeBranch(code, else_expr);
}

fn writePayload(self: *Transpile, code: *const Code, first: TokenIndex) Error!void {
    try self.writeSpan(code.payloadSpan(first));
    try self.write(" ");
}

fn writeBranch(self: *Transpile, code: *const Code, node: Node.Index) Error!void {
    if (try self.writeMarkupOrControl(code, node)) return;
    if (code.ast.nodeTag(node) == .grouped_expression) return self.writeGroup(code, node);
    try self.writeWrapped("txt", code, node);
}

fn writeGroup(self: *Transpile, code: *const Code, node: Node.Index) Error!void {
    try self.print("{s}.ele(\n", .{self.zx});
    self.indent += 4;
    try self.writeIndent();
    try self.write(".fragment,\n");
    try self.writeIndent();
    try self.write(".{\n");
    self.indent += 4;
    try self.writeIndent();
    try self.print(".children = {s}.chs(.{{\n", .{self.zx});
    self.indent += 4;
    try self.writeIndent();
    try self.write("(");
    try self.writeChildNode(code, code.ast.nodeData(node).node_and_token[0]);
    try self.write("),\n");
    self.indent -= 4;
    try self.writeIndent();
    try self.write("}),\n");
    self.indent -= 4;
    try self.writeIndent();
    try self.write("},\n");
    self.indent -= 4;
    try self.writeIndent();
    try self.write(")");
}

fn writeLoopValue(self: *Transpile, code: *const Code, node: Node.Index) Error!void {
    if (try self.writeMarkupOrControl(code, node)) return;
    if (code.ast.nodeTag(node) == .grouped_expression) return self.writeGroup(code, node);
    try self.writeWrapped("expr", code, node);
}

fn writeFor(self: *Transpile, code: *const Code, full: std.zig.Ast.full.For) Error!void {
    const n = self.nextLoop();
    const names = .{ self.zx, n };
    const else_expr = full.ast.else_expr.unwrap();

    try self.print("{s}_for_blk_{d}: {{\n", names);
    self.indent += 4;
    try self.writeIndent();
    try self.print("const _{0s}_children_{1d} = {0s}.chsN(", names);
    try self.writeForLen(code, full.ast.inputs);
    // Zig runs a loop's `else` once it ends; its content follows the items.
    if (else_expr != null) try self.write(" + 1");
    try self.write(");\n");
    if (full.inline_token != null) {
        // Each unrolled iteration counts against the default quota of 1000 branches.
        try self.writeIndent();
        try self.write("@setEvalBranchQuota(1_000_000);\n");
    }

    try self.writeIndent();
    if (full.inline_token != null) try self.write("inline ");
    try self.write("for (");
    for (full.ast.inputs) |input| {
        try self.writeNode(code, input);
        try self.write(", ");
    }
    const payload = code.payloadSpan(full.payload_token);
    try self.write("0..) |");
    try self.writeSpan(.{ .start = payload.start + 1, .end = payload.end - 1 });
    try self.print(", {s}_i_{d}| {{\n", names);
    self.indent += 4;
    try self.writeIndent();
    try self.print("_{0s}_children_{1d}[{0s}_i_{1d}] = ", names);
    try self.writeLoopValue(code, full.ast.then_expr);
    try self.write(";\n");
    self.indent -= 4;
    try self.writeIndent();
    try self.write("}\n");

    if (else_expr) |node| {
        try self.writeIndent();
        try self.print("_{0s}_children_{1d}[_{0s}_children_{1d}.len - 1] = ", names);
        try self.writeLoopValue(code, node);
        try self.write(";\n");
    }
    try self.writeIndent();
    try self.print("break :{0s}_for_blk_{1d} {0s}.ele(.fragment, .{{ .children = _{0s}_children_{1d} }});\n", names);
    self.indent -= 4;
    try self.writeIndent();
    try self.write("}");
}

// The length of the first input that has one; `0..` does not.
fn writeForLen(self: *Transpile, code: *const Code, inputs: []const Node.Index) Error!void {
    for (inputs) |input| {
        if (code.ast.nodeTag(input) != .for_range) {
            try self.writeOperand(code, input);
            return self.write(".len");
        }
        const start, const optional_end = code.ast.nodeData(input).node_and_opt_node;
        const end = optional_end.unwrap() orelse continue;
        try self.writeOperand(code, end);
        try self.write(" - ");
        return self.writeOperand(code, start);
    }
    // Only open ranges: not valid Zig, so let the compiler say so.
    try self.write("0");
}

// Parenthesized unless it binds tighter than `-` and `.len`.
fn writeOperand(self: *Transpile, code: *const Code, node: Node.Index) Error!void {
    var depth: u32 = 0;
    const is_plain = for (code.ast.firstToken(node)..code.ast.lastToken(node) + 1) |token| {
        switch (code.ast.tokenTag(@intCast(token))) {
            .l_paren, .l_bracket, .l_brace => depth += 1,
            .r_paren, .r_bracket, .r_brace => depth -= 1,
            .identifier, .number_literal, .builtin, .period, .period_asterisk, .question_mark, .string_literal, .char_literal => {},
            else => if (depth == 0) break false,
        }
    } else true;
    if (!is_plain) try self.write("(");
    try self.writeNode(code, node);
    if (!is_plain) try self.write(")");
}

fn writeWhile(self: *Transpile, code: *const Code, full: std.zig.Ast.full.While) Error!void {
    const n = self.nextLoop();
    const names = .{ self.zx, n };

    try self.printMapped("{s}_whl_blk_{d}: {{\n", names, code.tokenSpan(full.ast.while_token).start);
    self.indent += 4;
    try self.writeIndent();
    try self.print("var _{s}_list_{d} = @import(\"std\").ArrayList(@import(\"zx\").Component).empty;\n", names);
    try self.writeIndent();
    try self.writeSpan(code.tokenSpan(full.ast.while_token));
    try self.write(" (");
    try self.writeNode(code, full.ast.cond_expr);
    try self.write(") ");
    if (full.payload_token) |token| try self.writePayload(code, token);
    if (full.ast.cont_expr.unwrap()) |node| {
        try self.write(": (");
        try self.writeNode(code, node);
        try self.write(") ");
    }
    try self.writeAppend(code, full.ast.then_expr, names);
    if (full.ast.else_expr.unwrap()) |node| {
        try self.write(" else ");
        if (full.error_token) |token| try self.writePayload(code, token);
        try self.writeAppend(code, node, names);
    }
    try self.write("\n");
    try self.writeIndent();
    try self.print("break :{0s}_whl_blk_{1d} {0s}.ele(.fragment, .{{ .children = _{0s}_list_{1d}.items }});\n", names);
    self.indent -= 4;
    try self.writeIndent();
    try self.write("}");
}

fn writeAppend(self: *Transpile, code: *const Code, node: Node.Index, names: struct { []const u8, u32 }) Error!void {
    try self.write("{\n");
    self.indent += 4;
    try self.writeIndent();
    try self.print("_{0s}_list_{1d}.append({0s}.getAlloc(), ", names);
    try self.writeLoopValue(code, node);
    try self.write(") catch unreachable;\n");
    self.indent -= 4;
    try self.writeIndent();
    try self.write("}");
}

fn writeSwitch(self: *Transpile, code: *const Code, full: std.zig.Ast.full.Switch) Error!void {
    try self.writeSpan(code.tokenSpan(full.ast.switch_token));
    try self.write(" (");
    try self.writeNode(code, full.ast.condition);
    try self.write(") {\n");
    self.indent += 4;
    for (full.ast.cases) |node| {
        const case = code.ast.fullSwitchCase(node).?;
        try self.writeIndent();
        try self.writeSpan(code.caseSpan(case));
        try self.write(" => ");
        if (case.payload_token) |token| try self.writePayload(code, token);
        try self.writeCaseValue(code, case.ast.target_expr);
        try self.write(",\n");
    }
    self.indent -= 4;
    try self.writeIndent();
    try self.write("}");
}

fn writeCaseValue(self: *Transpile, code: *const Code, node: Node.Index) Error!void {
    if (try self.writeMarkupOrControl(code, node)) return;
    switch (code.ast.nodeTag(node)) {
        .string_literal => try self.writeWrapped("txt", code, node),
        .grouped_expression => {
            const inner = code.ast.nodeData(node).node_and_token[0];
            if (try self.writeMarkupOrControl(code, inner)) return;
            if (code.hasBlockIn(code.nodeSpan(inner))) return self.writeChildNode(code, inner);
            try self.writeWrapped("txt", code, inner);
        },
        else => try self.writeNode(code, node),
    }
}

pub const NormalizedText = struct {
    text: []const u8,
    // Space before `text` when a newline would glue it to a prior `{expr}` or `</tag>`.
    leading_space: bool = false,
};

// HTML-like inline spacing for the text at `start..end` of `source`; null when it is only layout.
pub fn normalizeText(source: []const u8, start: u32, end: u32) ?NormalizedText {
    if (start >= end or end > source.len) return null;
    const text = source[start..end];
    const follows_newline = start > 0 and isNewline(source[start - 1]);
    const precedes_newline = end < source.len and isNewline(source[end]);

    const without_leading = std.mem.trimStart(u8, text, &std.ascii.whitespace);
    const leading = text[0 .. text.len - without_leading.len];
    if (without_leading.len == 0) {
        return if (follows_newline or hasNewline(leading)) null else .{ .text = text };
    }
    const trimmed = std.mem.trimEnd(u8, without_leading, &std.ascii.whitespace);
    const trailing = without_leading[trimmed.len..];

    const strips_leading = follows_newline or hasNewline(leading);
    const strips_trailing = precedes_newline or hasNewline(trailing);
    return .{
        .text = text[if (strips_leading) leading.len else 0..if (strips_trailing) leading.len + trimmed.len else text.len],
        .leading_space = strips_leading and continuesInlineSibling(source[0..start]),
    };
}

fn isNewline(c: u8) bool {
    return c == '\n' or c == '\r';
}

fn hasNewline(text: []const u8) bool {
    return std.mem.findAny(u8, text, "\n\r") != null;
}

// Whether text on a new line follows `{expr}` or `</tag>`; `{" "}` already is the space.
fn continuesInlineSibling(source: []const u8) bool {
    const before = std.mem.trimEnd(u8, source, &std.ascii.whitespace);
    if (std.mem.endsWith(u8, before, "}")) return !endsWithBlankExpr(before);
    if (!std.mem.endsWith(u8, before, ">")) return false;
    const open = std.mem.findScalarLast(u8, before, '<') orelse return false;
    return before[open + 1] == '/';
}

fn endsWithBlankExpr(source: []const u8) bool {
    var depth: u32 = 0;
    var i = source.len;
    while (i > 0) {
        i -= 1;
        switch (source[i]) {
            '}' => depth += 1,
            '{' => {
                depth -= 1;
                if (depth > 0) continue;
                const inner = std.mem.trim(u8, source[i + 1 .. source.len - 1], &std.ascii.whitespace);
                if (inner.len == 0) return true;
                const is_string = inner.len >= 2 and (inner[0] == '"' or inner[0] == '\'') and inner[inner.len - 1] == inner[0];
                return is_string and std.mem.trim(u8, inner[1 .. inner.len - 1], &std.ascii.whitespace).len == 0;
            },
            else => {},
        }
    }
    return false;
}
