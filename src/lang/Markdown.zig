/// Markdown to ZX. The file is a struct: the frontmatter is its body, and the markdown becomes
/// `render(self)`, which sees the file's fields as constants. With fields or components it is
/// `render(self, allocator)`; without, it runs at comptime.
const Markdown = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const Parse = @import("Parse.zig");
const Span = Parse.Span;

arena: Allocator,
source: [:0]const u8,
is_pure: bool,
out: std.ArrayList(u8) = .empty,
segments: std.ArrayList(Segment) = .empty,
errors: std.ArrayList(Parse.Error) = .empty,
fields: std.ArrayList(Field) = .empty,
has_component: bool = false,
block_count: usize = 0,
// Put on the next opening tag.
root_attribute: []const u8 = "",

pub const Error = Allocator.Error || error{ PureMdEmbed, UserDeclaredRender };

const Field = struct {
    name: []const u8,
    is_used: bool = false,
};

const allocator_name = "zx_allocator";
const allocator_attribute = " @allocator={" ++ allocator_name ++ "}";

pub const Options = struct {
    // `.md`: ZX embeds are forbidden and inline `{…}` and `<…>` stay text.
    pure_md: bool = false,
};

// A run of source that is in the output as is.
pub const Segment = struct {
    src: u32,
    out: u32,
    len: u32,
};

pub const Mapped = struct {
    source: [:0]const u8,
    segments: []const Segment,
    // Positioned in the Markdown.
    errors: []const Parse.Error,
    arena: std.heap.ArenaAllocator.State,

    pub fn deinit(self: *Mapped, gpa: Allocator) void {
        self.arena.promote(gpa).deinit();
        self.* = undefined;
    }

    pub fn toOut(self: Mapped, src: usize) ?usize {
        return self.convert(src, "src", "out");
    }

    pub fn toSrc(self: Mapped, out: usize) ?usize {
        return self.convert(out, "out", "src");
    }

    // The end of a segment counts too, unless another one starts there.
    fn convert(self: Mapped, offset: usize, comptime from: []const u8, comptime to: []const u8) ?usize {
        var result: ?usize = null;
        for (self.segments) |segment| {
            const start = @field(segment, from);
            if (offset < start or offset > start + segment.len) continue;
            result = @field(segment, to) + (offset - start);
            if (offset < start + segment.len) break;
        }
        return result;
    }
};

pub fn transpile(gpa: Allocator, source: []const u8) ![]const u8 {
    return transpileWithOptions(gpa, source, .{});
}

pub fn transpileWithOptions(gpa: Allocator, source: []const u8, options: Options) Error![]const u8 {
    var mapped = try transpileMapped(gpa, source, options);
    defer mapped.deinit(gpa);
    return gpa.dupe(u8, mapped.source);
}

pub fn transpileMapped(gpa: Allocator, source: []const u8, options: Options) Error!Mapped {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var self: Markdown = .{
        .arena = arena,
        .source = try arena.dupeSentinel(u8, source, 0),
        .is_pure = options.pure_md,
    };
    try self.writeDocument();
    return .{
        .source = try self.out.toOwnedSliceSentinel(arena, 0),
        .segments = self.segments.items,
        .errors = self.errors.items,
        .arena = arena_instance.state,
    };
}

fn writeDocument(self: *Markdown) Error!void {
    const frontmatter = frontmatterSpan(self.source);
    var body: u32 = 0;
    var frontmatter_errors: []const Parse.Error = &.{};
    if (frontmatter) |span| {
        frontmatter_errors = try self.readFields(span);
        body = self.lineEnd(span.end);
    }

    // Once for what the signature depends on, then for real.
    try self.writeBlocks(body, "", "");
    const has_allocator = self.fields.items.len > 0 or self.has_component;
    const is_wrapped = self.block_count > 1 or (has_allocator and std.mem.startsWith(u8, self.out.items, "<>"));
    self.out.clearRetainingCapacity();
    self.segments.clearRetainingCapacity();
    self.errors.clearRetainingCapacity();
    try self.errors.appendSlice(self.arena, frontmatter_errors);

    if (frontmatter) |span| {
        const end_of_line = self.lineEnd(span.end);
        if (span.end == end_of_line) try self.errors.append(self.arena, .{
            .span = .{ .start = 0, .end = 3 },
            .message = "the frontmatter is never closed; expected '---'",
        });
        const content = std.mem.trim(u8, self.source[span.start..span.end], &std.ascii.whitespace);
        if (content.len > 0) {
            try self.copy(content);
            try self.write("\n\n");
        }
    }
    if (self.block_count == 0) return;

    const uses_self = for (self.fields.items) |field| {
        if (field.is_used) break true;
    } else false;
    try self.print("pub fn render({s}: @This(){s}) @import(\"zx\").Component {{\n", .{
        if (uses_self) "self" else "_",
        if (has_allocator) ", " ++ allocator_name ++ ": @import(\"zx\").Allocator" else "",
    });
    for (self.fields.items) |field| {
        if (field.is_used) try self.print("    const {0s} = self.{0s};\n", .{field.name});
    }

    try self.write("    return (");
    if (has_allocator) self.root_attribute = allocator_attribute;
    if (is_wrapped) {
        try self.write("<div");
        try self.endOpenTag(">\n");
    }
    try self.writeBlocks(body, if (is_wrapped) "        " else "", if (is_wrapped) "\n" else "");
    try self.write(if (is_wrapped) "    </div>);\n}\n" else ");\n}\n");
}

// What is between the `---` lines, up to the end of the file without a closing one.
pub fn frontmatterSpan(source: []const u8) ?Span {
    const first_line_end = std.mem.findScalar(u8, source, '\n') orelse return null;
    if (!isFence(source[0..first_line_end])) return null;
    const start = first_line_end + 1;
    var pos = start;
    while (pos < source.len) {
        const end = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        if (isFence(source[pos..end])) return .{ .start = @intCast(start), .end = @intCast(pos) };
        pos = end + 1;
    }
    return .{ .start = @intCast(start), .end = @intCast(source.len) };
}

fn isFence(line: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, line, " \t\r"), "---");
}

// Returns the syntax errors.
fn readFields(self: *Markdown, frontmatter: Span) Error![]const Parse.Error {
    const zig = try self.arena.dupeSentinel(u8, self.source[frontmatter.start..frontmatter.end], 0);
    const tree = try Parse.parse(self.arena, zig, .zx);
    const ast = &tree.root.ast;
    for (ast.rootDecls()) |node| {
        if (ast.fullContainerField(node)) |field| {
            if (!field.ast.tuple_like) try self.fields.append(self.arena, .{ .name = ast.tokenSlice(field.ast.main_token) });
            continue;
        }
        var buffer: [1]std.zig.Ast.Node.Index = undefined;
        const name = if (ast.fullFnProto(&buffer, node)) |proto|
            proto.name_token orelse continue
        else if (ast.fullVarDecl(node)) |decl|
            decl.ast.mut_token + 1
        else
            continue;
        if (std.mem.eql(u8, ast.tokenSlice(name), "render")) return error.UserDeclaredRender;
    }

    const errors = try self.arena.dupe(Parse.Error, tree.errors);
    for (errors) |*e| {
        e.span.start += frontmatter.start;
        e.span.end += frontmatter.start;
    }
    return errors;
}

fn write(self: *Markdown, bytes: []const u8) Error!void {
    try self.out.appendSlice(self.arena, bytes);
}

fn print(self: *Markdown, comptime fmt: []const u8, args: anytype) Error!void {
    try self.out.print(self.arena, fmt, args);
}

// `text` is a slice of `source`.
fn copy(self: *Markdown, text: []const u8) Error!void {
    if (text.len == 0) return;
    try self.segments.append(self.arena, .{
        .src = @intCast(text.ptr - self.source.ptr),
        .out = @intCast(self.out.items.len),
        .len = @intCast(text.len),
    });
    try self.write(text);
}

fn writeText(self: *Markdown, text: []const u8) Error!void {
    try self.print("{{\"{f}\"}}", .{std.zig.fmtString(text)});
}

// For between double quotes.
fn writeAttribute(self: *Markdown, text: []const u8) Error!void {
    for (text) |c| {
        if (c == '"') try self.write("&quot;") else try self.out.append(self.arena, c);
    }
}

fn endOpenTag(self: *Markdown, end: []const u8) Error!void {
    try self.write(self.root_attribute);
    self.root_attribute = "";
    try self.write(end);
}

// Behind the newline.
fn lineEnd(self: *const Markdown, pos: u32) u32 {
    const newline = std.mem.findScalarPos(u8, self.source, pos, '\n') orelse return @intCast(self.source.len);
    return @intCast(newline + 1);
}

fn lineAt(self: *const Markdown, pos: u32) []const u8 {
    return std.mem.trimEnd(u8, self.source[pos..self.lineEnd(pos)], "\r\n");
}

fn isBlank(line: []const u8) bool {
    return std.mem.findNone(u8, line, " \t\r\n") == null;
}

fn writeBlocks(self: *Markdown, start: u32, before: []const u8, after: []const u8) Error!void {
    self.block_count = 0;
    var pos = start;
    while (pos < self.source.len) {
        const line = self.lineAt(pos);
        if (isBlank(line) or isLinkDefinition(line)) {
            pos = self.lineEnd(pos);
            continue;
        }
        self.block_count += 1;
        try self.write(before);
        pos = try self.writeBlock(pos, line);
        try self.write(after);
    }
}

// Returns where the next block starts. Every line of prose is a paragraph of its own.
fn writeBlock(self: *Markdown, pos: u32, line: []const u8) Error!u32 {
    if (listMarker(line)) |marker| return self.writeList(pos, marker);
    if (std.mem.startsWith(u8, line, "    ")) return self.writeIndentedCode(pos);

    const text = std.mem.trimStart(u8, line, " \t");
    const next = self.lineEnd(pos);
    if (isThematicBreak(text)) {
        try self.write("<hr");
        try self.endOpenTag(" />");
        return next;
    }
    switch (text[0]) {
        '#' => {
            const level = std.mem.findNone(u8, text, "#") orelse text.len;
            if (level <= 6 and level < text.len and text[level] == ' ') {
                try self.writeHeading(level, std.mem.trim(u8, text[level..], " \t"));
                return next;
            }
        },
        '`', '~' => if (fenceLen(text) >= 3) return self.writeFencedCode(pos, text),
        '>' => return self.writeQuote(pos),
        '|' => if (try self.writeTable(pos)) |end| return end,
        '<' => if (try self.writeComponent(pos + @as(u32, @intCast(line.len - text.len)))) |end| return end,
        else => {},
    }
    try self.write("<p");
    try self.endOpenTag(">");
    try self.writeInline(std.mem.trimEnd(u8, text, " \t"));
    try self.write("</p>");
    return next;
}

// `[label]: destination`
fn isLinkDefinition(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "[")) return false;
    const close = std.mem.findScalar(u8, line, ']') orelse return false;
    return close > 1 and std.mem.startsWith(u8, line[close..], "]:") and !isBlank(line[close + 2 ..]);
}

fn isThematicBreak(text: []const u8) bool {
    if (std.mem.findScalar(u8, "*-_", text[0]) == null) return false;
    var count: usize = 0;
    for (text) |c| {
        if (c == text[0]) count += 1 else if (c != ' ' and c != '\t') return false;
    }
    return count >= 3;
}

fn writeHeading(self: *Markdown, level: usize, text: []const u8) Error!void {
    try self.print("<h{d}", .{level});
    // A trailing `{#id}` names the heading and links it to itself.
    const id_start = std.mem.findLast(u8, text, "{#") orelse text.len;
    if (headingIdLen(text[id_start..]) != text.len - id_start or id_start == text.len) {
        try self.endOpenTag(">");
        try self.writeInline(text);
    } else {
        const id = text[id_start + 2 .. text.len - 1];
        try self.print(" id=\"{s}\"", .{id});
        try self.endOpenTag(">");
        try self.print("<a href=\"#{s}\" class=\"heading-anchor\">", .{id});
        try self.writeInline(std.mem.trimEnd(u8, text[0..id_start], " \t"));
        try self.write("</a>");
    }
    try self.print("</h{d}>", .{level});
}

// Length of the `{#id}` that `text` starts with, or zero.
fn headingIdLen(text: []const u8) usize {
    if (!std.mem.startsWith(u8, text, "{#")) return 0;
    for (text[2..], 2..) |c, i| {
        if (c == '}') return if (i > 2) i + 1 else 0;
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return 0;
    }
    return 0;
}

fn writeIndentedCode(self: *Markdown, start: u32) Error!u32 {
    try self.write("<pre");
    try self.endOpenTag("><code>");
    var pos = start;
    var code: std.ArrayList(u8) = .empty;
    while (pos < self.source.len) : (pos = self.lineEnd(pos)) {
        const line = self.lineAt(pos);
        if (!std.mem.startsWith(u8, line, "    ")) break;
        try code.print(self.arena, "{s}\n", .{line[4..]});
    }
    try self.writeText(std.mem.trimEnd(u8, code.items, "\n"));
    try self.write("</code></pre>");
    return pos;
}

fn fenceLen(text: []const u8) usize {
    return std.mem.findNone(u8, text, text[0..1]) orelse text.len;
}

fn writeFencedCode(self: *Markdown, start: u32, opening: []const u8) Error!u32 {
    const fence = opening[0..fenceLen(opening)];
    var words = std.mem.tokenizeAny(u8, opening[fence.len..], " \t");
    try self.write("<pre");
    try self.endOpenTag("><code");
    if (words.next()) |language| {
        try self.write(" class=\"language-");
        try self.writeAttribute(language);
        try self.write("\"");
    }
    try self.write(">");

    const content = self.lineEnd(start);
    var pos = content;
    while (pos < self.source.len) : (pos = self.lineEnd(pos)) {
        const line = std.mem.trim(u8, self.lineAt(pos), " \t");
        if (std.mem.startsWith(u8, line, fence) and fenceLen(line) == line.len) break;
    }
    const code = std.mem.trimEnd(u8, self.source[content..pos], "\r\n");
    if (code.len > 0) try self.writeText(code);
    try self.write("</code></pre>");
    return self.lineEnd(pos);
}

const alerts = std.StaticStringMapWithEql([]const u8, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{ "[!NOTE]", "note" },
    .{ "[!TIP]", "tip" },
    .{ "[!IMPORTANT]", "important" },
    .{ "[!WARNING]", "warning" },
    .{ "[!CAUTION]", "caution" },
});

// `> [!NOTE]` is a callout with its lines joined; other quotes keep their line breaks.
fn writeQuote(self: *Markdown, start: u32) Error!u32 {
    var separator: ?[]const u8 = null;
    var is_first = true;
    var closing: []const u8 = "</blockquote>";
    var pos = start;
    while (pos < self.source.len) : (pos = self.lineEnd(pos)) {
        const line = std.mem.trim(u8, self.lineAt(pos), " \t");
        if (line.len == 0) continue;
        if (line[0] != '>') break;
        const text = std.mem.trimStart(u8, line[1..], " \t");
        if (text.len == 0) continue;
        if (separator == null) {
            separator = "<br />";
            if (alerts.get(text)) |class| {
                separator = "{\" \"}";
                closing = "</div>";
                try self.print("<div class=\"callout {s}\"", .{class});
                try self.endOpenTag(">");
                continue;
            }
            try self.write("<blockquote");
            try self.endOpenTag(">");
        }
        if (!is_first) try self.write(separator.?);
        is_first = false;
        try self.writeInline(text);
    }
    if (separator == null) {
        try self.write("<blockquote");
        try self.endOpenTag(">");
    }
    try self.write(closing);
    return pos;
}

const ListMarker = struct {
    // `-`, `+`, `*`, `.` or `)`
    kind: u8,
    text: []const u8,
};

fn listMarker(line: []const u8) ?ListMarker {
    const text = std.mem.trimStart(u8, line, " \t");
    if (text.len == 0) return null;
    const at = switch (text[0]) {
        '-', '+', '*' => 0,
        '0'...'9' => std.mem.findNone(u8, text, "0123456789") orelse return null,
        else => return null,
    };
    if (at > 0 and text[at] != '.' and text[at] != ')') return null;
    const rest = text[at + 1 ..];
    if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) return null;
    if (isThematicBreak(text)) return null;
    return .{ .kind = text[at], .text = std.mem.trim(u8, rest, " \t") };
}

// Items may be apart; nested ones join their parent's list.
fn writeList(self: *Markdown, start: u32, first: ListMarker) Error!u32 {
    const tag = if (first.kind == '.' or first.kind == ')') "ol" else "ul";
    try self.print("<{s}", .{tag});
    try self.endOpenTag(">");
    var pos = start;
    while (pos < self.source.len) : (pos = self.lineEnd(pos)) {
        const line = self.lineAt(pos);
        if (isBlank(line)) continue;
        const item = listMarker(line) orelse break;
        if (item.kind != first.kind) break;
        try self.write("<li>");
        try self.writeInline(try self.writeCheckbox(item.text));
        try self.write("</li>");
    }
    try self.print("</{s}>", .{tag});
    return pos;
}

fn writeCheckbox(self: *Markdown, item: []const u8) Error![]const u8 {
    if (item.len < 4 or item[0] != '[' or item[2] != ']' or (item[3] != ' ' and item[3] != '\t')) return item;
    try self.write(switch (item[1]) {
        'x', 'X' => "<input type=\"checkbox\" checked=\"\" disabled=\"\" /> ",
        ' ', '\t' => "<input type=\"checkbox\" disabled=\"\" /> ",
        else => return item,
    });
    return std.mem.trimStart(u8, item[3..], " \t");
}

fn tableRow(line: []const u8) ?[]const u8 {
    const row = std.mem.trim(u8, line, " \t");
    if (row.len < 2 or row[0] != '|' or row[row.len - 1] != '|') return null;
    return row[1 .. row.len - 1];
}

fn isDelimiterRow(row: []const u8) bool {
    var cells = std.mem.splitScalar(u8, row, '|');
    while (cells.next()) |cell| {
        var dashes = std.mem.trim(u8, cell, " \t");
        dashes = std.mem.cutPrefix(u8, dashes, ":") orelse dashes;
        dashes = std.mem.cutSuffix(u8, dashes, ":") orelse dashes;
        if (dashes.len == 0 or std.mem.findNone(u8, dashes, "-") != null) return false;
    }
    return true;
}

// Null unless a delimiter row follows the header.
fn writeTable(self: *Markdown, start: u32) Error!?u32 {
    const header = tableRow(self.lineAt(start)) orelse return null;
    const delimiter = self.lineEnd(start);
    if (!isDelimiterRow(tableRow(self.lineAt(delimiter)) orelse return null)) return null;

    try self.write("<table");
    try self.endOpenTag("><thead>");
    try self.writeTableRow(header, "th");
    try self.write("</thead>");
    var pos = self.lineEnd(delimiter);
    const body = pos;
    while (pos < self.source.len) : (pos = self.lineEnd(pos)) {
        const row = tableRow(self.lineAt(pos)) orelse break;
        if (pos == body) try self.write("<tbody>");
        try self.writeTableRow(row, "td");
    }
    try self.write(if (pos > body) "</tbody></table>" else "</table>");
    return pos;
}

fn writeTableRow(self: *Markdown, row: []const u8, tag: []const u8) Error!void {
    try self.write("<tr>");
    var start: usize = 0;
    while (start <= row.len) {
        var end = start;
        while (end < row.len and row[end] != '|') end += if (row[end] == '\\') 2 else 1;
        end = @min(end, row.len);
        try self.print("<{s}>", .{tag});
        try self.writeInline(std.mem.trim(u8, row[start..end], " \t"));
        try self.print("</{s}>", .{tag});
        start = end + 1;
    }
    try self.write("</tr>");
}

// Null when the line only starts with an inline element, or with none at all.
fn writeComponent(self: *Markdown, start: u32) Error!?u32 {
    if (!startsElement(self.source[start..])) return null;
    const markup = try Parse.parseMarkup(self.arena, self.source, start, @intCast(self.source.len));
    const element = markup.element;
    const is_closed = element.kind == .self_closing or element.close != null;
    const line_end = self.lineEnd(start);
    var end = element.span.end;
    if (is_closed) {
        if (end <= line_end and !isBlank(self.source[end..line_end])) return null;
    } else {
        end = line_end;
        while (end < self.source.len and !isBlank(self.lineAt(end))) end = self.lineEnd(end);
        end = start + @as(u32, @intCast(std.mem.trimEnd(u8, self.source[start..end], &std.ascii.whitespace).len));
    }
    if (self.is_pure) return if (markup.errors.len == 0) error.PureMdEmbed else null;

    try self.errors.appendSlice(self.arena, markup.errors);
    self.noteUses(markup);
    const tag_end = if (is_closed) element.open_end - @as(u32, if (element.kind == .self_closing) 2 else 1) else end;
    try self.copy(self.source[start..tag_end]);
    try self.endOpenTag("");
    try self.copy(self.source[tag_end..end]);
    return if (isBlank(self.source[end..self.lineEnd(end)])) self.lineEnd(end) else end;
}

// `<name` or `<>`, but not `<https://…>`.
fn startsElement(text: []const u8) bool {
    if (text.len < 2 or autolinkLen(text) > 0) return false;
    return std.ascii.isAlphabetic(text[1]) or text[1] == '_' or text[1] == '>';
}

fn autolinkLen(text: []const u8) usize {
    const end = std.mem.findScalar(u8, text, '>') orelse return 0;
    const scheme_end = std.mem.findScalar(u8, text[0..end], ':') orelse return 0;
    if (scheme_end < 2 or !std.ascii.isAlphabetic(text[1])) return 0;
    for (text[1..scheme_end]) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "+.-", c) == null) return 0;
    }
    if (std.mem.findAny(u8, text[scheme_end..end], " \t\r\n<") != null) return 0;
    return end + 1;
}

fn noteUses(self: *Markdown, markup: Parse.Markup) void {
    for (markup.elements) |element| {
        const name = self.source[element.name.start..element.name.end];
        if (name.len == 0) continue;
        if (std.ascii.isUpper(name[0]) or std.mem.findScalar(u8, name, '.') != null) self.has_component = true;
    }
    for (markup.codes) |code| {
        var previous: std.zig.Token.Tag = .invalid;
        for (code.ast.tokens.items(.tag), 0..) |tag, i| {
            defer previous = tag;
            if (tag != .identifier or previous == .period) continue;
            const name = code.ast.tokenSlice(@intCast(i));
            for (self.fields.items) |*field| {
                if (std.mem.eql(u8, field.name, name)) field.is_used = true;
            }
        }
    }
}

fn writeInline(self: *Markdown, text: []const u8) Error!void {
    var rest = text;
    while (rest.len > 0) {
        const len = try self.writeInlineElement(rest);
        rest = rest[len..];
    }
}

const inline_starts = "`*_~[]!<{\\";

// Returns how much of `text` it was; what is no markup is text.
fn writeInlineElement(self: *Markdown, text: []const u8) Error!usize {
    const markup_len: usize = switch (text[0]) {
        '`' => try self.writeCodeSpan(text),
        '*', '_', '~' => try self.writeEmphasis(text),
        '[' => try self.writeLink(text),
        '!' => try self.writeImage(text),
        '<' => try self.writeInlineTag(text),
        '\\' => escape: {
            if (text.len < 2 or !isPunctuation(text[1])) break :escape 0;
            try self.writeText(text[1..2]);
            break :escape 2;
        },
        else => 0,
    };
    if (markup_len > 0) return markup_len;

    const len = switch (text[0]) {
        ' ', '\t' => std.mem.findNone(u8, text, " \t"),
        '{' => @max(1, headingIdLen(text)),
        '!', ']' => 1,
        else => std.mem.findAnyPos(u8, text, 1, inline_starts),
    } orelse text.len;
    try self.writeText(text[0..len]);
    return len;
}

fn isPunctuation(c: u8) bool {
    return std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and c != ' ';
}

const CodeSpan = struct { content: []const u8, len: usize };

fn codeSpan(text: []const u8) ?CodeSpan {
    const fence = text[0..fenceLen(text)];
    var pos = fence.len;
    while (std.mem.findScalarPos(u8, text, pos, '`')) |at| {
        const len = fenceLen(text[at..]);
        pos = at + len;
        if (len == fence.len) return .{ .content = text[fence.len..at], .len = pos };
    }
    return null;
}

fn writeCodeSpan(self: *Markdown, text: []const u8) Error!usize {
    const span = codeSpan(text) orelse return 0;
    try self.write("<code>");
    try self.writeText(span.content);
    try self.write("</code>");
    return span.len;
}

fn writeEmphasis(self: *Markdown, text: []const u8) Error!usize {
    const run = fenceLen(text);
    const open, const close = switch (run) {
        1 => .{ "<em>", "</em>" },
        2 => if (text[0] == '~') .{ "<s>", "</s>" } else .{ "<strong>", "</strong>" },
        3 => .{ "<strong><em>", "</em></strong>" },
        else => return 0,
    };
    if (text[0] == '~' and run != 2) return 0;
    var end = run;
    while (std.mem.findScalarPos(u8, text, end, text[0])) |at| {
        end = at + fenceLen(text[at..]);
        if (end - at != run) continue;
        try self.write(open);
        try self.writeInline(text[run..at]);
        try self.write(close);
        return end;
    }
    return 0;
}

const Link = struct {
    text: []const u8,
    // Null for `[text][label]`.
    destination: ?[]const u8,
    len: usize,
};

fn parseLink(text: []const u8) ?Link {
    var end: usize = 1;
    while (end < text.len and text[end] != ']') {
        end += switch (text[end]) {
            '[' => return null,
            '\\' => 2,
            '`' => (codeSpan(text[end..]) orelse return null).len,
            else => 1,
        };
    }
    if (end + 1 >= text.len) return null;
    const label = text[1..end];
    const target = text[end + 2 ..];
    switch (text[end + 1]) {
        '[' => {
            const close = std.mem.findScalar(u8, target, ']') orelse return null;
            return .{ .text = label, .destination = null, .len = end + 2 + close + 1 };
        },
        '(' => {
            var pos = std.mem.findNone(u8, target, " \t") orelse return null;
            const is_quoted = target[pos] == '<';
            if (is_quoted) pos += 1;
            const start = pos;
            pos = std.mem.findAnyPos(u8, target, pos, if (is_quoted) "<>\n" else " \t()[]\"'") orelse return null;
            const destination = target[start..pos];
            if (is_quoted) pos += 1;

            pos = std.mem.findNonePos(u8, target, pos, " \t") orelse return null;
            if (target[pos] == '"' or target[pos] == '\'') {
                const title_end = std.mem.findScalarPos(u8, target, pos + 1, target[pos]) orelse return null;
                pos = std.mem.findNonePos(u8, target, title_end + 1, " \t") orelse return null;
            }
            if (target[pos] != ')') return null;
            return .{ .text = label, .destination = destination, .len = end + 2 + pos + 1 };
        },
        else => return null,
    }
}

fn writeLink(self: *Markdown, text: []const u8) Error!usize {
    const link = parseLink(text) orelse return 0;
    const href = link.destination orelse "";
    try self.write("<a");
    if (href.len > 0) {
        try self.write(" href=\"");
        try self.writeAttribute(href);
        try self.write("\"");
    }
    if (std.mem.startsWith(u8, href, "http://") or std.mem.startsWith(u8, href, "https://")) {
        try self.write(" target=\"_blank\" rel=\"noopener noreferrer\"");
    }
    try self.write(">");
    var rest = link.text;
    while (rest.len > 0) {
        const len = switch (rest[0]) {
            '`' => try self.writeCodeSpan(rest),
            '\\' => try self.writeInlineElement(rest),
            else => text: {
                const end = std.mem.findAny(u8, rest, "`\\") orelse rest.len;
                try self.writeText(rest[0..end]);
                break :text end;
            },
        };
        rest = rest[len..];
    }
    try self.write("</a>");
    return link.len;
}

fn writeImage(self: *Markdown, text: []const u8) Error!usize {
    if (!std.mem.startsWith(u8, text, "![")) return 0;
    const link = parseLink(text[1..]) orelse return 0;
    const src = link.destination orelse return 0;
    try self.write("<img");
    if (src.len > 0) {
        try self.write(" src=\"");
        try self.writeAttribute(src);
        try self.write("\"");
    }
    try self.write(" alt=\"");
    var i: usize = 0;
    while (i < link.text.len) : (i += 1) {
        if (link.text[i] == '\\' and i + 1 < link.text.len and isPunctuation(link.text[i + 1])) i += 1;
        try self.writeAttribute(link.text[i..][0..1]);
    }
    try self.write("\" />");
    return 1 + link.len;
}

fn writeInlineTag(self: *Markdown, text: []const u8) Error!usize {
    const autolink_len = autolinkLen(text);
    if (autolink_len > 0) {
        const uri = text[1 .. autolink_len - 1];
        try self.write("<a href=\"");
        try self.writeAttribute(uri);
        try self.write("\">");
        try self.writeText(uri);
        try self.write("</a>");
        return autolink_len;
    }
    if (!startsElement(text)) return 0;
    const start: u32 = @intCast(text.ptr - self.source.ptr);
    const markup = try Parse.parseMarkup(self.arena, self.source, start, start + @as(u32, @intCast(text.len)));
    if (markup.errors.len > 0) return 0;

    const len = markup.element.span.len();
    if (self.is_pure) {
        try self.writeText(text[0..len]);
    } else {
        self.noteUses(markup);
        try self.copy(text[0..len]);
    }
    return len;
}
