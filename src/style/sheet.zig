const std = @import("std");
const core = @import("core.zig");
const properties = @import("properties.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Style = properties.Style;
const Nested = properties.Nested;

// The class names of a `style.zig`: `zx.style.css(@import("style.zig")).button`. They come from
// the file and the declaration, so the rules aren't compiled into the app.
pub fn css(comptime M: type) Classes(M) {
    return .{};
}

fn Classes(comptime M: type) type {
    @setEvalBranchQuota(100_000);
    const decls = @typeInfo(M).@"struct".decl_names;
    var names: [decls.len][]const u8 = undefined;
    var attrs: [decls.len]std.lang.Type.Struct.FieldAttributes = undefined;
    var n: usize = 0;
    for (decls) |decl| {
        if (std.mem.eql(u8, decl, "prefix")) continue;
        const name: []const u8 = className(M, decl);
        names[n] = decl;
        attrs[n] = .{ .default_value_ptr = @ptrCast(&name) };
        n += 1;
    }
    if (@typeInfo(M).@"struct".field_names.len == 0)
        return @Struct(.auto, null, names[0..n], &@as([n]type, @splat([]const u8)), attrs[0..n]);
    // For ZLS, which can't evaluate `@Struct`: the LSP gives it `M` with the classes as fields.
    return M;
}

// `pages/login/style.zig`'s `button_primary` is `login-button-primary`, unless the file
// has a `pub const prefix`.
pub fn className(comptime M: type, comptime decl: []const u8) []const u8 {
    comptime {
        const prefix: []const u8 = if (@hasDecl(M, "prefix")) M.prefix else pathPrefix(@typeName(M));
        var name = decl[0..decl.len].*;
        std.mem.replaceScalar(u8, &name, '_', '-');
        const final = name;
        return prefix ++ &final;
    }
}

fn pathPrefix(comptime type_name: []const u8) []const u8 {
    comptime {
        const path = std.mem.cutPrefix(u8, type_name, "pages.") orelse type_name;
        const dir = std.mem.cutSuffix(u8, path, "style") orelse (path ++ ".");
        var out: []const u8 = "";
        for (dir) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_' => out = out ++ .{c},
            else => if (out.len > 0 and out[out.len - 1] != '-') {
                out = out ++ "-";
            },
        };
        return out;
    }
}

// Writes the rules of `M`'s `pub` declarations, in order.
pub fn write(gpa: Allocator, comptime M: type, w: *Writer) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (@typeInfo(M).@"struct".decl_names) |decl| {
        if (comptime std.mem.eql(u8, decl, "prefix")) continue;
        switch (@TypeOf(@field(M, decl))) {
            Style => try writeRule(arena, "." ++ comptime className(M, decl), &@field(M, decl), w),
            []const Nested => for (@field(M, decl)) |*rule| try writeNested(arena, "", rule[0], &rule[1], w),
            type => {},
            else => |T| if (@typeInfo(T) != .@"fn") @compileError(@typeName(M) ++ "." ++ decl ++ " is a " ++ @typeName(T) ++
                "; a pub declaration here must be a zx.Style or a []const zx.style.Nested"),
        }
    }
}

// Nested rules are written out in full, for browsers without CSS nesting.
fn writeRule(arena: Allocator, selector: []const u8, style: *const Style, w: *Writer) anyerror!void {
    var declarations: Writer.Allocating = .init(arena);
    try core.formatDeclarations(style, properties.selectors, &declarations.writer);
    const text = std.mem.trimEnd(u8, declarations.written(), " ");
    if (selector.len == 0) {
        try w.writeAll(text);
    } else if (text.len > 0) {
        try w.print("{s} {{ {s} }}\n", .{ selector, text });
    }
    try writeSelected(arena, selector, style, '&', w);
    for (style.nest) |*rule| try writeNested(arena, selector, rule[0], &rule[1], w);
    try writeSelected(arena, selector, style, '@', w);
}

fn writeSelected(arena: Allocator, selector: []const u8, style: *const Style, comptime start: u8, w: *Writer) anyerror!void {
    @setEvalBranchQuota(20_000);
    inline for (@typeInfo(@TypeOf(properties.selectors)).@"struct".field_names) |name| {
        const nested = @field(properties.selectors, name);
        if (nested[0] != start) continue;
        if (@field(style, name)) |s| try writeNested(arena, selector, nested, s, w);
    }
}

fn writeNested(arena: Allocator, parent: []const u8, selector: []const u8, style: *const Style, w: *Writer) anyerror!void {
    if (selector[0] != '@') return writeRule(arena, try join(arena, parent, selector), style, w);
    try w.print("{s} {{\n", .{selector});
    try writeRule(arena, parent, style, w);
    try w.writeAll("}\n");
}

// `.a, .b` with `&:hover, > svg` is `.a:hover, .a > svg, .b:hover, .b > svg`.
fn join(arena: Allocator, parent: []const u8, nested: []const u8) ![]const u8 {
    if (parent.len == 0) return nested;
    var out: std.ArrayList(u8) = .empty;
    var parents: Selectors = .{ .rest = parent };
    while (parents.next()) |p| {
        var children: Selectors = .{ .rest = nested };
        while (children.next()) |child| {
            if (out.items.len > 0) try out.appendSlice(arena, ", ");
            if (std.mem.findScalar(u8, child, '&') == null) {
                try out.print(arena, "{s} {s}", .{ p, child });
            } else {
                try out.appendSlice(arena, try std.mem.replaceOwned(u8, arena, child, "&", p));
            }
        }
    }
    return out.items;
}

const Selectors = struct {
    rest: []const u8,

    fn next(self: *Selectors) ?[]const u8 {
        if (self.rest.len == 0) return null;
        var depth: usize = 0;
        var quote: ?u8 = null;
        for (self.rest, 0..) |c, i| {
            if (quote) |q| {
                if (c == q) quote = null;
                continue;
            }
            switch (c) {
                '"', '\'' => quote = c,
                '(', '[' => depth += 1,
                ')', ']' => depth -|= 1,
                ',' => if (depth == 0) {
                    defer self.rest = self.rest[i + 1 ..];
                    return std.mem.trim(u8, self.rest[0..i], " \n");
                },
                else => {},
            }
        }
        defer self.rest = "";
        return std.mem.trim(u8, self.rest, " \n");
    }
};
