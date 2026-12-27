// Tree-sitter for the Storage panel's files, off the page's main thread (see `zx.worker`).
const std = @import("std");
const zx = @import("zx");
const highlighting = @import("editor_core").highlight;
const Service = @import("syntax").Service;

var made: ?Service = null;

fn service() *Service {
    if (made == null) made = .init(zx.allocator);
    return &made.?;
}

pub fn highlight(arena: std.mem.Allocator, request: highlighting.Request) !highlighting.Response {
    return service().highlight(arena, request);
}

pub fn close(id: u32) void {
    service().close(id);
}
