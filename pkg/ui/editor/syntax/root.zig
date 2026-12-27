// Highlighting and folding from tree-sitter, for whatever grammars were built in.
pub const Document = @import("Document.zig");
pub const Service = @import("Service.zig");
pub const Grammar = @import("Grammar.zig");

test {
    _ = @import("syntax_test.zig");
    @import("std").testing.refAllDecls(@This());
}
