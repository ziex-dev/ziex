const std = @import("std");
const lang = @import("lang");
const lsp = @import("lsp");
const docs = @import("../data/elements.zig");
const html_hover = @import("hover.zig");
const props = @import("props.zig");

const Parse = lang.Parse;
const builtins = lang.Ast.check.builtins;

const CompletionItem = lsp.types.completion.Item;
pub const CompletionResult = lsp.types.completion.Result;

const Context = union(enum) {
    // `closes` is the name of the element a closing tag is for.
    tag: struct { prefix: []const u8, closes: ?[]const u8 = null },
    attribute: struct { prefix: []const u8, tag: []const u8 },
};

// HTML and ZX completions, with a component's props when `resolver` can read them. Null
// outside of tags, where ZLS may know more.
pub fn complete(arena: std.mem.Allocator, tree: *const Parse, offset: u32, resolver: ?*props.Resolver) !?CompletionResult {
    var items: std.ArrayList(CompletionItem) = .empty;
    switch (contextAt(tree, offset) orelse return null) {
        .tag => |tag| {
            if (tag.closes) |name| {
                // After a dot, editors complete only what's behind it.
                const typed = if (std.mem.findScalarLast(u8, tag.prefix, '.')) |dot| tag.prefix[0 .. dot + 1] else "";
                if (std.mem.startsWith(u8, name, typed) and prefixMatches(tag.prefix, name) and name.len > typed.len)
                    try items.append(arena, .{ .label = name[typed.len..], .kind = .Class, .detail = "closes the element", .sortText = "!" });
            }
            if (items.items.len == 0) try appendTagCompletions(arena, &items, tag.prefix, tag.closes != null);
            if (tag.closes == null) if (resolver) |r| for (try r.tagNames()) |name| {
                if (!prefixMatches(tag.prefix, name.text)) continue;
                try items.append(arena, .{
                    .label = name.text,
                    .kind = if (name.is_component) .Function else .Module,
                    .detail = if (name.is_component) "ZX component" else "import",
                    // Above the HTML elements.
                    .sortText = try arena.print("0{s}", .{name.text}),
                });
            };
        },
        .attribute => |attribute| {
            const bare = std.mem.cutPrefix(u8, attribute.prefix, "@");
            try appendBuiltinCompletions(arena, &items, bare orelse attribute.prefix, bare != null);
            if (bare == null) {
                try appendAttributeCompletions(arena, &items, attribute.tag, attribute.prefix);
                if (resolver) |r| try appendPropCompletions(arena, &items, r, attribute.tag, attribute.prefix);
            }
        },
    }
    if (items.items.len == 0) return null;
    return .{ .completion_list = .{ .isIncomplete = false, .items = items.items } };
}

// Of ZLS's completions, those that can be (the start of) a tag: components, by name instead
// of as a call, and the namespaces they may be in.
pub fn onlyTags(arena: std.mem.Allocator, result: ?CompletionResult) !?CompletionResult {
    const all = switch (result orelse return null) {
        .completion_list => |list| list.items,
        .completion_items => |items| items,
    };
    var items: std.ArrayList(CompletionItem) = .empty;
    for (all) |found| {
        var item = found;
        switch (item.kind orelse continue) {
            .Function, .Method => {
                if (!std.mem.endsWith(u8, item.detail orelse "", "Component")) continue;
                item.insertText = null;
                item.insertTextFormat = .PlainText;
                if (item.textEdit) |*edit| switch (edit.*) {
                    inline else => |*e| e.newText = item.label,
                };
            },
            .Struct, .Module, .Class => {},
            else => continue,
        }
        try items.append(arena, item);
    }
    if (items.items.len == 0) return null;
    return .{ .completion_list = .{ .isIncomplete = false, .items = items.items } };
}

fn contextAt(tree: *const Parse, offset: u32) ?Context {
    const element = tree.elementAt(offset) orelse return null;
    if (offset == element.span.start) return null;
    if (offset <= element.name.end) {
        return .{ .tag = .{ .prefix = textBefore(tree, element.name, offset) } };
    }
    if (element.close) |close| {
        if (offset > close.span.start + 1 and offset <= close.name.end) {
            return .{ .tag = .{ .prefix = textBefore(tree, close.name, offset), .closes = tree.text(element.name) } };
        }
    }
    if (offset > element.open_end or (offset == element.open_end and element.is_tag_closed)) return null;

    const tag = tree.text(element.name);
    for (element.attributes) |attribute| {
        if (!attribute.span.touches(offset) or offset == attribute.span.start) continue;
        const is_named = attribute.kind == .regular or attribute.kind == .builtin;
        if (!is_named or !attribute.name.touches(offset)) return null;
        return .{ .attribute = .{ .prefix = textBefore(tree, attribute.name, offset), .tag = tag } };
    }
    return .{ .attribute = .{ .prefix = "", .tag = tag } };
}

fn textBefore(tree: *const Parse, name: Parse.Span, offset: u32) []const u8 {
    return tree.source[@min(name.start, offset)..offset];
}

fn appendTagCompletions(
    arena: std.mem.Allocator,
    items: *std.ArrayList(CompletionItem),
    prefix: []const u8,
    closing: bool,
) !void {
    const elements = lang.Ast.check.elements;

    // Typing an uppercase prefix means a ZX component name, not an HTML tag.
    if (prefix.len > 0 and std.ascii.isUpper(prefix[0])) return;

    if (prefixMatches(prefix, "fragment")) {
        const insert: []const u8 = if (closing) "fragment" else "fragment>$0</fragment>";
        try items.append(arena, .{
            .label = "fragment",
            .kind = .Class,
            .detail = "ZX fragment",
            .insertText = insert,
            .insertTextFormat = if (closing) .PlainText else .Snippet,
            .filterText = "fragment",
            .sortText = "0fragment",
            .documentation = .{
                .markup_content = .{
                    .kind = .markdown,
                    .value = "**`<fragment>`** - Ziex fragment element (renders children with no wrapper).",
                },
            },
        });
    }

    for (docs.elementNames()) |name| {
        if (!prefixMatches(prefix, name)) continue;
        const doc = docs.element(name);
        const desc = if (doc) |d| truncate(d.description, 120) else "";
        const insert: []const u8 = if (closing)
            name
        else if (elements.isVoid(name))
            try arena.print("{s} />", .{name})
        else
            try arena.print("{s}>$0</{s}>", .{ name, name });
        try items.append(arena, .{
            .label = name,
            .kind = .Class,
            .detail = "HTML element",
            .insertText = insert,
            .insertTextFormat = if (closing or elements.isVoid(name)) .PlainText else .Snippet,
            .filterText = name,
            .sortText = try arena.print("1{s}", .{name}),
            .documentation = .{
                .markup_content = .{
                    .kind = .markdown,
                    .value = try arena.print("**`<{s}>`**\n\n{s}", .{ name, desc }),
                },
            },
        });
    }
}

fn appendAttributeCompletions(
    arena: std.mem.Allocator,
    items: *std.ArrayList(CompletionItem),
    tag: []const u8,
    prefix: []const u8,
) !void {
    // Custom / ZX components don't take standard HTML attributes.
    if (lang.Ast.check.elements.isCustomOrComponent(tag)) return;

    var seen: std.StringHashMapUnmanaged(void) = .empty;

    if (tag.len > 0) {
        for (docs.elementAttributeKeys()) |key| {
            if (!std.mem.startsWith(u8, key, tag)) continue;
            if (key.len <= tag.len or key[tag.len] != '\t') continue;
            const attr = key[tag.len + 1 ..];
            if (!prefixMatches(prefix, attr)) continue;
            if ((try seen.getOrPut(arena, attr)).found_existing) continue;
            try items.append(arena, try makeAttrItem(arena, attr, tag, "1"));
        }
    }

    for (docs.globalAttributeNames()) |attr| {
        if (!prefixMatches(prefix, attr)) continue;
        if ((try seen.getOrPut(arena, attr)).found_existing) continue;
        try items.append(arena, try makeAttrItem(arena, attr, tag, "2"));
    }
}

fn appendPropCompletions(
    arena: std.mem.Allocator,
    items: *std.ArrayList(CompletionItem),
    r: *props.Resolver,
    tag: []const u8,
    prefix: []const u8,
) !void {
    if (!lang.Ast.check.elements.isComponent(tag)) return;
    const c = r.component(tag) orelse return;
    for (c.fields) |f| {
        if (!prefixMatches(prefix, f.name)) continue;
        // `children` comes from the element's content.
        if (std.mem.eql(u8, f.name, "children")) continue;
        const is_string = std.mem.eql(u8, f.type, "[]const u8");
        try items.append(arena, .{
            .label = f.name,
            .kind = .Field,
            .detail = if (f.default) |d| try arena.print("{s} = {s}", .{ f.type, d }) else f.type,
            .insertText = if (is_string) try arena.print("{s}=\"$1\"", .{f.name}) else try arena.print("{s}={{$1}}", .{f.name}),
            .insertTextFormat = .Snippet,
            // Required props first, above the builtins.
            .sortText = try arena.print("{s}{s}", .{ if (f.default == null) "!0" else "!1", f.name }),
            .documentation = .{ .markup_content = .{ .kind = .markdown, .value = try c.fieldMarkdown(arena, f) } },
        });
    }
}

fn appendBuiltinCompletions(
    arena: std.mem.Allocator,
    items: *std.ArrayList(CompletionItem),
    prefix: []const u8,
    has_at: bool,
) !void {
    for (builtins.names()) |full| {
        const bare = if (full.len > 0 and full[0] == '@') full[1..] else full;
        if (!prefixMatches(prefix, bare) and !prefixMatches(prefix, full)) continue;

        const name = if (has_at) bare else full;
        const insert = if (builtins.isFlag(full))
            name
        else
            try arena.print("{s}={{$1}}", .{name});

        const md = try html_hover.builtinAttributeMarkdown(arena, full) orelse "ZX builtin attribute";

        try items.append(arena, .{
            .label = full,
            .kind = .Property,
            .detail = "ZX builtin attribute",
            .insertText = insert,
            .insertTextFormat = .Snippet,
            .filterText = full,
            .sortText = try arena.print("0{s}", .{full}),
            .documentation = .{
                .markup_content = .{
                    .kind = .markdown,
                    .value = md,
                },
            },
        });
    }
}

fn makeAttrItem(
    arena: std.mem.Allocator,
    attr: []const u8,
    tag: []const u8,
    sort_prefix: []const u8,
) !CompletionItem {
    const doc = docs.attribute(tag, attr);
    const value: []const u8 = if (doc) |d| blk: {
        if (tag.len > 0) {
            break :blk try arena.print(
                "**`{s}`** attribute of `<{s}>`\n\n{s}",
                .{ attr, tag, truncate(d.description, 200) },
            );
        }
        break :blk try arena.print(
            "**`{s}`** attribute\n\n{s}",
            .{ attr, truncate(d.description, 200) },
        );
    } else try arena.print("**`{s}`** attribute", .{attr});

    return .{
        .label = attr,
        .kind = .Property,
        .detail = "HTML attribute",
        .insertText = try arena.print("{s}=\"$1\"", .{attr}),
        .insertTextFormat = .Snippet,
        .sortText = try arena.print("{s}{s}", .{ sort_prefix, attr }),
        .documentation = .{
            .markup_content = .{
                .kind = .markdown,
                .value = value,
            },
        },
    };
}

fn prefixMatches(prefix: []const u8, candidate: []const u8) bool {
    if (prefix.len == 0) return true;
    if (prefix.len > candidate.len) return false;
    return std.ascii.startsWithIgnoreCase(candidate, prefix);
}

fn truncate(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    return text[0..max];
}
