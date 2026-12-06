//! Builds the client wasm in its own Web Worker, while `../worker.zig` builds the server.
const std = @import("std");
const compile = @import("../compile.zig");
const assets = @import("../assets.zig");

pub const File = compile.File;
pub const Built = compile.Built;

pub fn build(a: std.mem.Allocator, files: []const File) !Built {
    return compile.build(a, files, .client);
}

/// Downloads the compiler now, so the first Run doesn't wait for it.
pub fn warm() void {
    assets.loadAll() catch {};
}

pub fn clearCache() void {
    compile.clearCache();
}
