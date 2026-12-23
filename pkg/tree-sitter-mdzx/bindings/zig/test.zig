const std = @import("std");
const testing = std.testing;

const ts = @import("tree_sitter");
const root = @import("tree_sitter_mdzx");
const Language = ts.Language;
const Parser = ts.Parser;

test "can load block grammar" {
    const parser = Parser.create();
    defer parser.destroy();

    const lang: *const ts.Language = Language.fromRaw(root.language());
    defer lang.destroy();

    try parser.setLanguage(lang);
    try testing.expectEqual(lang, parser.getLanguage());
}

test "can load inline grammar" {
    const parser = Parser.create();
    defer parser.destroy();

    const lang: *const ts.Language = Language.fromRaw(root.inlineLanguage());
    defer lang.destroy();

    try parser.setLanguage(lang);
    try testing.expectEqual(lang, parser.getLanguage());
}

test "dual grammar, block leaves opaque inline, inline parses emphasis" {
    const source = "Hello *world*.\n";
    const parser = ts.Parser.create();
    defer parser.destroy();

    parser.setLanguage(ts.Language.fromRaw(root.language())) catch unreachable;
    const block = parser.parseString(source, null) orelse unreachable;
    defer block.destroy();

    const document = block.rootNode();
    try testing.expectEqualStrings("source_file", document.kind());

    var found_inline: ?ts.Node = null;
    var i: u32 = 0;
    while (i < document.childCount()) : (i += 1) {
        const child = document.child(i) orelse continue;
        if (std.mem.eql(u8, child.kind(), "paragraph")) {
            var j: u32 = 0;
            while (j < child.childCount()) : (j += 1) {
                const gc = child.child(j) orelse continue;
                if (std.mem.eql(u8, gc.kind(), "inline")) {
                    found_inline = gc;
                    break;
                }
            }
        }
    }
    const inline_node = found_inline orelse return error.NoInlineNode;

    var has_emphasis_in_block = false;
    var k: u32 = 0;
    while (k < inline_node.childCount()) : (k += 1) {
        const c = inline_node.child(k) orelse continue;
        if (std.mem.eql(u8, c.kind(), "emphasis")) has_emphasis_in_block = true;
    }
    try testing.expect(!has_emphasis_in_block);

    parser.setLanguage(ts.Language.fromRaw(root.inlineLanguage())) catch unreachable;
    const range = inline_node.range();
    try parser.setIncludedRanges(&.{range});
    const inline_tree = parser.parseString(source, null) orelse unreachable;
    defer inline_tree.destroy();

    const inline_root = inline_tree.rootNode();
    var saw_emphasis = false;
    var n: u32 = 0;
    while (n < inline_root.childCount()) : (n += 1) {
        const c = inline_root.child(n) orelse continue;
        if (std.mem.eql(u8, c.kind(), "emphasis")) saw_emphasis = true;
    }
    try testing.expect(saw_emphasis);
}
