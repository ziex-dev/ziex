// The client side of the Language Server Protocol, on lsp-kit's types.
pub const lsp = @import("lsp");
pub const types = lsp.types;

pub const Client = @import("Client.zig");
pub const Document = @import("Document.zig");
pub const results = @import("results.zig");
pub const uri = @import("uri.zig");

test {
    _ = @import("client_test.zig");
    @import("std").testing.refAllDecls(@This());
}
