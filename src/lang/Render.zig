const Render = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Node = std.zig.Ast.Node;
const Writer = std.Io.Writer;

const Parse = @import("Parse.zig");
const Span = Parse.Span;
const Code = Parse.Code;
const Block = Parse.Block;
const Element = Parse.Element;
const Child = Parse.Child;

tree: *const Parse,
w: *Writer,
indent: u32 = 0,
// Set at the start of a line, where whitespace is indentation.
at_line_start: bool = false,

const Error = Writer.Error;

const indent_width = 4;

// `tree` in canonical format; it must have no errors.
pub fn renderAlloc(gpa: Allocator, tree: *const Parse) ![:0]u8 {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    // Unlike `root.ast`, this one has no gaps that would influence the layout.
    var zig: std.ArrayList(u8) = .empty;
    var end: u32 = 0;
    for (tree.root.blocks, 0..) |block, i| {
        try zig.print(arena, "{s} " ++ placeholder ++ " ", .{ tree.source[end..block.span.start], i });
        end = block.span.end;
    }
    try zig.appendSlice(arena, tree.source[end..]);
    const ast: std.zig.Ast = try .parse(arena, try zig.toOwnedSliceSentinel(arena, 0), .{ .mode = .zig });
    const formatted = try ast.renderAlloc(arena);

    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var pos: usize = 0;
    for (tree.root.blocks, 0..) |*block, i| {
        const name = try arena.print(placeholder, .{i});
        const at = std.mem.findPos(u8, formatted, pos, name).?;
        try out.writer.writeAll(formatted[pos..at]);
        pos = at + name.len;

        var self: Render = .{ .tree = tree, .w = &out.writer, .indent = lineIndent(formatted[0..at]) };
        try self.renderBlock(block, hasNewline(tree.text(block.element.span)));
    }
    try out.writer.writeAll(formatted[pos..]);
    return out.toOwnedSliceSentinel(0);
}

const placeholder = "__ZX_BLOCK_{d}__";

fn lineIndent(before: []const u8) u32 {
    const line = before[if (std.mem.findScalarLast(u8, before, '\n')) |newline| newline + 1 else 0..];
    return @intCast((std.mem.findNone(u8, line, " ") orelse line.len) / indent_width);
}

fn hasNewline(text: []const u8) bool {
    return std.mem.findScalar(u8, text, '\n') != null;
}

fn isBlank(text: []const u8) bool {
    return std.mem.findNone(u8, text, &std.ascii.whitespace) == null;
}

fn writeSpan(self: *Render, span: Span) Error!void {
    try self.w.writeAll(self.tree.text(span));
}

fn writeLine(self: *Render) Error!void {
    try self.w.writeByte('\n');
    try self.w.splatByteAll(' ', self.indent * indent_width);
}

// `(<…>)`, closed at the current indentation.
fn renderBlock(self: *Render, block: *const Block, is_multiline: bool) Error!void {
    const before: Span = .{ .start = block.span.start, .end = block.element.span.start };
    const after: Span = .{ .start = block.element.span.end, .end = block.span.end };
    try self.w.writeByte('(');
    if (is_multiline or self.hasComment(before) or self.hasComment(after)) {
        self.indent += 1;
        try self.renderComments(before);
        try self.writeLine();
        try self.renderElement(block.element);
        try self.renderComments(after);
        self.indent -= 1;
        try self.writeLine();
    } else try self.renderElement(block.element);
    try self.w.writeByte(')');
}

// A block inside a control flow expression.
fn renderNestedBlock(self: *Render, block: *const Block, is_multiline: bool) Error!void {
    self.indent += 1;
    defer self.indent -= 1;
    try self.renderBlock(block, is_multiline or hasNewline(self.tree.text(block.span)));
}

fn hasComment(self: *const Render, range: Span) bool {
    for (self.tree.comments) |comment| {
        if (range.contains(comment.start)) return true;
    }
    return false;
}

fn renderComments(self: *Render, range: Span) Error!void {
    for (self.tree.comments) |comment| {
        if (!range.contains(comment.start)) continue;
        try self.writeLine();
        try self.writeSpan(comment);
    }
}

fn renderElement(self: *Render, element: *const Element) Error!void {
    try self.renderOpenTag(element);
    if (element.kind == .self_closing) return;
    self.at_line_start = false;
    try self.renderChildren(element);
    try self.w.print("</{s}>", .{self.tree.text(element.name)});
}

fn renderOpenTag(self: *Render, element: *const Element) Error!void {
    if (self.hasComment(element.openTag())) return self.writeSpan(element.openTag());

    const attributes = element.attributes;
    const is_multiline = attributes.len > 0 and
        hasNewline(self.tree.source[element.name.end..attributes[0].span.start]);
    try self.w.print("<{s}", .{self.tree.text(element.name)});
    self.indent += 1;
    for (attributes) |attribute| {
        if (is_multiline) try self.writeLine() else try self.w.writeByte(' ');
        const value = attribute.value.span();
        if (value == null or attribute.kind == .shorthand or attribute.kind == .builtin_shorthand or attribute.kind == .spread) {
            try self.writeSpan(attribute.span);
        } else {
            try self.w.print("{s}={s}", .{ self.tree.text(attribute.name), self.tree.text(value.?) });
        }
    }
    self.indent -= 1;
    if (is_multiline) try self.writeLine();
    if (element.kind != .self_closing) return self.w.writeByte('>');
    try self.w.writeAll(if (is_multiline) "/>" else " />");
}

fn renderChildren(self: *Render, element: *const Element) Error!void {
    const has_content = for (element.children) |child| {
        if (child != .text or !isBlank(self.tree.text(child.text))) break true;
    } else false;
    if (!has_content) return if (element.children.len > 0) self.w.writeByte(' ');
    const is_vertical = hasNewline(self.tree.text(element.content()));

    if (is_vertical) self.indent += 1;
    var last_end = element.open_end;
    var is_first = true;
    for (element.children) |child| {
        const span = child.span();
        const newlines = std.mem.countScalar(u8, self.tree.source[last_end..span.start], '\n');
        if (child == .text) {
            const text = self.tree.text(span);
            const is_space = newlines == 0 and !(is_vertical and is_first) and std.mem.findNone(u8, text, " ") == null;
            if (isBlank(text) and !is_space) continue;
        }
        if (is_vertical and (is_first or newlines > 0)) {
            if (newlines > 1 and !is_first) try self.w.writeByte('\n');
            try self.writeLine();
            self.at_line_start = true;
        }
        switch (child) {
            .element => |nested| try self.renderElement(nested),
            .expr => |expr| try self.renderExpr(expr),
            .text => try self.renderText(self.tree.text(span)),
            .comment => try self.w.writeAll(std.mem.trimStart(u8, self.tree.text(span), &std.ascii.whitespace)),
        }
        self.at_line_start = false;
        last_end = span.end;
        is_first = false;
    }
    if (is_vertical) {
        self.indent -= 1;
        try self.writeLine();
    }
}

// Whitespace around text matters, but only as a single space.
fn renderText(self: *Render, text: []const u8) Error!void {
    const without_leading = std.mem.trimStart(u8, text, &std.ascii.whitespace);
    const leading_len = text.len - without_leading.len;
    if (leading_len > if (self.at_line_start) self.indent * indent_width else 0) {
        if (without_leading.len > 0 or !self.at_line_start) try self.w.writeByte(' ');
    }
    const trimmed = std.mem.trimEnd(u8, without_leading, &std.ascii.whitespace);
    try self.w.writeAll(trimmed);
    const trailing = without_leading[trimmed.len..];
    if (trailing.len > 0 and std.mem.findNone(u8, trailing, " \t") == null) try self.w.writeByte(' ');
}

fn renderExpr(self: *Render, expr: Parse.Braced) Error!void {
    const code = expr.code;
    const node = code.expr().?;
    const control = Control.of(code, node) orelse return self.writeSpan(expr.span);
    // The layout below has no place for comments.
    if (hasZigComment(code)) return self.writeSpan(expr.span);

    // Branches are indented relative to the line of the opening brace.
    const indent = self.indent;
    defer self.indent = indent;
    if (control != .@"switch") self.indent -|= 1;

    try self.w.writeByte('{');
    switch (control) {
        .@"if" => |full| try self.renderIf(code, full, isMultilineIf(code, full)),
        .@"for" => |full| try self.renderFor(code, full, true),
        .@"while" => |full| try self.renderWhile(code, full),
        .@"switch" => |full| try self.renderSwitch(code, full),
    }
    try self.w.writeByte('}');
}

const Control = union(enum) {
    @"if": std.zig.Ast.full.If,
    @"for": std.zig.Ast.full.For,
    @"while": std.zig.Ast.full.While,
    @"switch": std.zig.Ast.full.Switch,

    fn of(code: *const Code, node: Node.Index) ?Control {
        if (code.ast.fullIf(node)) |full| return .{ .@"if" = full };
        if (code.ast.fullFor(node)) |full| return .{ .@"for" = full };
        if (code.ast.fullWhile(node)) |full| return .{ .@"while" = full };
        if (code.ast.fullSwitch(node)) |full| return .{ .@"switch" = full };
        return null;
    }
};

fn hasZigComment(code: *const Code) bool {
    var end = code.start;
    for (0..code.ast.tokens.len) |token| {
        const span = code.tokenSpan(@intCast(token));
        if (std.mem.find(u8, code.text(.{ .start = end, .end = span.start }), "//") != null) return true;
        end = span.end;
    }
    return false;
}

fn renderControl(self: *Render, code: *const Code, control: Control) Error!void {
    switch (control) {
        .@"if" => |full| try self.renderIf(code, full, isMultilineIf(code, full)),
        .@"for" => |full| try self.renderFor(code, full, false),
        .@"while" => |full| try self.renderWhile(code, full),
        .@"switch" => |full| try self.renderSwitch(code, full),
    }
}

// Whether the author put the first branch on a line of its own.
fn isMultilineIf(code: *const Code, full: std.zig.Ast.full.If) bool {
    const branch = code.ast.firstToken(full.ast.then_expr);
    return hasNewline(code.text(.{ .start = code.tokenSpan(branch - 1).end, .end = code.tokenSpan(branch).start }));
}

fn renderIf(self: *Render, code: *const Code, full: std.zig.Ast.full.If, is_multiline: bool) Error!void {
    const is_grouped = code.ast.nodeTag(full.ast.cond_expr) == .grouped_expression;
    const condition = code.nodeText(full.ast.cond_expr);
    if (is_grouped) try self.w.print("if {s} ", .{condition}) else try self.w.print("if ({s}) ", .{condition});
    try self.renderPayload(code, full.payload_token);
    try self.renderBranch(code, full.ast.then_expr, is_multiline);

    const else_expr = full.ast.else_expr.unwrap() orelse return;
    if (is_multiline) try self.writeLine() else try self.w.writeByte(' ');
    try self.w.writeAll("else ");
    try self.renderPayload(code, full.error_token);
    try self.renderBranch(code, else_expr, is_multiline);
}

fn renderPayload(self: *Render, code: *const Code, token: ?std.zig.Ast.TokenIndex) Error!void {
    if (token) |first| try self.w.print("{s} ", .{code.text(code.payloadSpan(first))});
}

fn renderBranch(self: *Render, code: *const Code, node: Node.Index, is_multiline: bool) Error!void {
    if (code.blockOf(node)) |block| return self.renderNestedBlock(block, is_multiline);
    if (code.ast.fullIf(node)) |full| return self.renderIf(code, full, is_multiline);
    try self.w.writeAll(code.nodeText(node));
}

fn renderFor(self: *Render, code: *const Code, full: std.zig.Ast.full.For, is_outermost: bool) Error!void {
    if (full.inline_token != null) try self.w.writeAll("inline ");
    try self.w.writeAll("for (");
    for (full.ast.inputs, 0..) |input, i| {
        if (i > 0) try self.w.writeAll(", ");
        try self.w.writeAll(code.nodeText(input));
    }
    try self.w.writeAll(") ");
    try self.renderPayload(code, full.payload_token);

    const is_grouped = code.ast.nodeTag(full.ast.then_expr) == .grouped_expression;
    if (is_outermost and is_grouped) {
        try self.renderGroup(code, full.ast.then_expr);
    } else try self.renderBranch(code, full.ast.then_expr, false);

    const else_expr = full.ast.else_expr.unwrap() orelse return;
    try self.w.writeAll(" else ");
    try self.renderBranch(code, else_expr, false);
}

fn renderGroup(self: *Render, code: *const Code, node: Node.Index) Error!void {
    const inner = code.ast.nodeData(node).node_and_token[0];
    const outer_span = code.nodeSpan(node);
    const span = code.nodeSpan(inner);
    const is_multiline = hasNewline(code.text(.{ .start = outer_span.start, .end = span.start })) or
        hasNewline(code.text(.{ .start = span.end, .end = outer_span.end }));

    const indent = self.indent;
    defer self.indent = indent;
    try self.w.writeByte('(');
    if (is_multiline) {
        self.indent = indent + 2;
        try self.writeLine();
    }
    if (Control.of(code, inner)) |control| {
        self.indent -|= 1;
        try self.renderControl(code, control);
    } else if (code.blockOf(inner)) |block| {
        try self.renderBlock(block, hasNewline(self.tree.text(block.element.span)));
    } else try self.writeSpan(span);
    if (is_multiline) {
        self.indent = indent + 1;
        try self.writeLine();
    }
    try self.w.writeByte(')');
}

fn renderWhile(self: *Render, code: *const Code, full: std.zig.Ast.full.While) Error!void {
    try self.w.print("while ({s}) ", .{code.nodeText(full.ast.cond_expr)});
    try self.renderPayload(code, full.payload_token);
    if (full.ast.cont_expr.unwrap()) |node| try self.w.print(": ({s}) ", .{code.nodeText(node)});
    try self.renderBranch(code, full.ast.then_expr, false);

    const else_expr = full.ast.else_expr.unwrap() orelse return;
    try self.w.writeAll(" else ");
    try self.renderPayload(code, full.error_token);
    try self.renderBranch(code, else_expr, false);
}

fn renderSwitch(self: *Render, code: *const Code, full: std.zig.Ast.full.Switch) Error!void {
    try self.w.print("switch ({s}) {{", .{code.nodeText(full.ast.condition)});
    for (full.ast.cases) |node| {
        const case = code.ast.fullSwitchCase(node).?;
        const is_nested = code.ast.fullSwitch(case.ast.target_expr) != null;
        self.indent += 1;
        try self.writeLine();
        if (!is_nested) self.indent -= 1;
        try self.w.print("{s} => ", .{code.text(code.caseSpan(case))});
        try self.renderPayload(code, case.payload_token);
        try self.renderCaseValue(code, case.ast.target_expr);
        try self.w.writeByte(',');
        if (is_nested) self.indent -= 1;
    }
    try self.writeLine();
    try self.w.writeByte('}');
}

// Parens around markup or control flow are redundant here.
fn renderCaseValue(self: *Render, code: *const Code, node: Node.Index) Error!void {
    const is_grouped = code.ast.nodeTag(node) == .grouped_expression;
    const inner = if (is_grouped) code.ast.nodeData(node).node_and_token[0] else node;
    if (code.blockOf(inner)) |block| return self.renderNestedBlock(block, false);
    if (Control.of(code, inner)) |control| return self.renderControl(code, control);
    try self.w.writeAll(code.nodeText(node));
}
