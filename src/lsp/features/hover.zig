const std = @import("std");
const lang = @import("lang");
const docs = @import("../data/elements.zig");

const Parse = lang.Parse;
const elements = lang.Ast.check.elements;

// Documentation of the name at `span`.
pub const Hover = struct {
    markdown: []const u8,
    span: Parse.Span,

    fn init(markdown: ?[]const u8, span: Parse.Span) ?Hover {
        return .{ .markdown = markdown orelse return null, .span = span };
    }
};

pub const BuiltinAttrDoc = struct {
    // Full name including `@` prefix, e.g. `"@client"`.
    name: []const u8,
    description: []const u8,
    // Optional code snippet illustrating usage (Zig/ZX syntax).
    example: []const u8 = "",
};

pub const builtin_attrs = std.StaticStringMap(BuiltinAttrDoc).initComptime(.{
    .{
        "@client",
        BuiltinAttrDoc{
            .name = "@client",
            .description =
            \\Renders the component on the server, then hydrates it in the browser
            \\as client-side Zig. Components without it render on the server only.
            ,
            .example = "<Counter @client />",
        },
    },
    .{
        "@escaping",
        BuiltinAttrDoc{
            .name = "@escaping",
            .description =
            \\Controls HTML escaping of text content inside the element. Elements only.
            \\
            \\**Values**
            \\- `.html` - escape HTML special characters (default).
            \\- `.none` - output raw HTML as-is. Use only with trusted content.
            ,
            .example = "<div @escaping={.none}>{raw_html}</div>",
        },
    },
    .{
        "@async",
        BuiltinAttrDoc{
            .name = "@async",
            .description =
            \\Controls asynchronous rendering of a component.
            \\
            \\**Values**
            \\- `.sync` - render synchronously (default).
            \\- `.stream` - render asynchronously; streams the result with an inline script replacement.
            ,
            .example = "<HeavyWidget @async={.stream} />",
        },
    },
    .{
        "@caching",
        BuiltinAttrDoc{
            .name = "@caching",
            .description =
            \\Caches the component output for the given duration. Not for elements, or with `@client`.
            \\
            \\Pass a duration string such as `"10s"`, `"5m"`, `"1h"`, `"1d"`,
            \\optionally followed by `:key` to invalidate it with `zx.cache.components().delete("key")`.
            \\Each set of props is cached on its own; with children, a key is required.
            \\
            \\**Examples**: `"10s"`, `"5m:header"`, `"1h"`
            ,
            .example = "<Article @caching=\"5m\" />",
        },
    },
    .{
        "@allocator",
        BuiltinAttrDoc{
            .name = "@allocator",
            .description =
            \\Passes an allocator to descendant components that allocate memory.
            \\
            \\Use the shorthand `@{allocator}` as a convenient alternative to
            \\`@allocator={allocator}`.
            ,
            .example = "<section @allocator={arena}><MyComponent /></section>",
        },
    },
    .{
        "@fallback",
        BuiltinAttrDoc{
            .name = "@fallback",
            .description =
            \\Specifies a fallback component to render while an `@async={.stream}`
            \\component is loading.
            ,
            .example = "<HeavyWidget @async={.stream} @fallback={(<Spinner />)} />",
        },
    },
});

pub fn hover(arena: std.mem.Allocator, tree: *const Parse, offset: u32) !?Hover {
    const element = tree.elementAt(offset) orelse return null;
    const tag = tree.text(element.name);
    const names = [_]?Parse.Span{ element.name, if (element.close) |close| close.name else null };
    for (names) |name| {
        const span = name orelse continue;
        if (span.touches(offset)) return .init(try elementMarkdown(arena, tag), span);
    }
    for (element.attributes) |attribute| {
        if (attribute.kind == .spread or !attribute.name.touches(offset)) continue;
        const name = tree.text(attribute.name);
        return .init(switch (attribute.kind) {
            .regular, .shorthand => try attributeMarkdown(arena, tag, name),
            .builtin => try builtinAttributeMarkdown(arena, name),
            .builtin_shorthand => try builtinAttributeMarkdown(arena, try arena.print("@{s}", .{name})),
            .spread => unreachable,
        }, attribute.name);
    }
    return null;
}

// Build Markdown documentation for an element tag name, or null if unknown.
fn elementMarkdown(arena: std.mem.Allocator, name: []const u8) !?[]const u8 {
    if (elements.isCustomOrComponent(name)) return null;
    const doc = docs.element(name) orelse return null;

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;

    try w.print("**`<{s}>`**\n\n", .{doc.name});

    if (doc.description.len > 0) {
        try w.print("{s}\n", .{doc.description});
    }

    if (doc.href.len > 0) {
        try w.print("\n[MDN Reference]({s})\n", .{doc.href});
    }
    return out.written();
}

// Build Markdown documentation for an attribute, or null if unknown.
fn attributeMarkdown(arena: std.mem.Allocator, tag: []const u8, attr: []const u8) !?[]const u8 {
    if (elements.isCustomOrComponent(tag)) return null;
    const doc = docs.attribute(tag, attr) orelse return null;

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;

    if (tag.len > 0) {
        try w.print("**`{s}`** attribute of `<{s}>`\n\n", .{ doc.name, tag });
    } else {
        try w.print("**`{s}`** attribute\n\n", .{doc.name});
    }

    if (doc.description.len > 0) {
        try w.print("{s}\n", .{doc.description});
    }
    if (doc.href.len > 0) {
        try w.print("\n[MDN Reference]({s})\n", .{doc.href});
    }
    return out.written();
}

// Build Markdown documentation for a ZX builtin attribute, or null if unknown.
// `name` must include the `@` prefix (e.g. `"@client"`).
pub fn builtinAttributeMarkdown(arena: std.mem.Allocator, name: []const u8) !?[]const u8 {
    const doc = builtin_attrs.get(name) orelse return null;

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;

    try w.print("**`{s}`** - ZX builtin attribute\n\n", .{doc.name});
    try w.print("{s}\n", .{doc.description});
    if (doc.example.len > 0) {
        try w.print("\n```zx\n{s}\n```\n", .{doc.example});
    }
    return out.written();
}
