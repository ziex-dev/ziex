// What an editor asks of whoever highlights its text, usually `syntax` in a Web Worker.
const Model = @import("Model.zig");
const Token = @import("tokens.zig").Token;

pub const Request = struct {
    // Of the text, the same for as long as it's open.
    id: u32,
    language: []const u8,
    // The whole text, when it isn't known yet.
    text: ?[]const u8 = null,
    // Then what was done to it, in order.
    edits: []const []const Model.Change = &.{},
    // The part to highlight.
    from: u32,
    to: u32,
};

pub const Response = struct {
    // The text isn't known, e.g. as the worker was restarted, and has to be sent whole.
    unknown: bool = false,
    tokens: []const Token = &.{},
    // Null when it can't tell, for folding by indentation.
    folds: ?[]const Model.FoldRange = null,
};
