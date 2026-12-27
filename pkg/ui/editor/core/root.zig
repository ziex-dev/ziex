// Editing without a screen: everything here runs anywhere Zig does.
pub const Model = @import("Model.zig");
pub const Text = @import("Text.zig");
pub const Selection = @import("Selection.zig");
pub const History = @import("History.zig");
pub const Display = @import("Display.zig");
pub const Language = @import("Language.zig");
pub const Regex = @import("Regex.zig");
pub const Search = @import("Search.zig");
pub const Snippet = @import("Snippet.zig");
pub const change = @import("change.zig");
pub const commands = @import("commands.zig");
pub const diff = @import("diff.zig");
pub const fuzzy = @import("fuzzy.zig");
pub const highlight = @import("highlight.zig");
pub const lexer = @import("lexer.zig");
pub const keymap = @import("keymap.zig");
pub const tokens = @import("tokens.zig");
pub const unicode = @import("unicode.zig");

pub const Command = commands.Command;

test {
    _ = @import("commands_test.zig");
    @import("std").testing.refAllDecls(@This());
}
