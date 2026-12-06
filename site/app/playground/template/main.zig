const std = @import("std");
const zx = @import("zx");
const pg = @import("Playground.zig");

pub fn main() !void {
    const io = zx.Io.default();
    const allocator = std.heap.page_allocator;
    var aw = std.Io.Writer.Allocating.init(allocator);

    const decls = @typeInfo(pg).@"struct".decl_names;
    var rendered = false;
    inline for (decls) |name| {
        if (@typeInfo(@TypeOf(@field(pg, name))) == .@"fn") {
            const component = try render(allocator, io, name);
            try component.render(&aw.writer, .{});
            rendered = true;
        }
    }

    if (!rendered) {
        try std.Io.File.stdout().writeStreamingAll(io,
            \\<pre>
            \\No pub component found in Playground.zig
            \\
            \\Export a component, page or layout, for example:
            \\
            \\- pub fn Playground() zx.Component
            \\- pub fn Playground(allocator: zx.Allocator) zx.Component
            \\- pub fn Playground(ctx: *zx.ComponentContext) zx.Component
            \\- pub fn Page(ctx: zx.PageContext) zx.Component
            \\</pre>
        );
        return;
    }

    try std.Io.File.stdout().writeStreamingAll(io, aw.written());
}

// Calls each export the way the app does: pages and layouts like the router,
// anything else like `<Name />` in markup.
fn render(allocator: zx.Allocator, io: std.Io, comptime name: []const u8) !zx.Component {
    const func = @field(pg, name);
    const params = @typeInfo(@TypeOf(func)).@"fn".param_types;
    const ctx: zx.PageContext = .init(request(allocator), .{ .arena = allocator }, allocator, io);

    // `PageContext` and `LayoutContext` are one type: `(ctx)` is a page, `(ctx, children)` a layout.
    const is_page = (params.len == 1 and params[0] == zx.PageContext) or
        (params.len == 0 and comptime std.mem.eql(u8, name, "Page"));
    if (is_page) return zx.server.callPage(func, ctx);

    const is_layout = (params.len == 2 and params[0] == zx.LayoutContext and params[1] == zx.Component) or
        (params.len == 1 and params[0] == zx.Component);
    if (is_layout) return zx.server.callLayout(func, ctx, .none);

    var x = zx.x.allocInit(allocator, .{});
    return x.cmp(func, .{}, .{ .name = name }, .{});
}

fn request(allocator: zx.Allocator) zx.server.Request {
    return .{
        .url = "https://ziex.dev/playground",
        .method = .GET,
        .pathname = "playground",
        .headers = .{},
        .arena = allocator,
    };
}
