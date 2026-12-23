const zx = @import("zx");
const bench_opts = @import("bench_opts");

pub fn main(init: zx.Init) !void {
    var app = try zx.App.init(init, zx.allocator, .{}, {});
    defer app.deinit();

    if (comptime bench_opts.use_httpz and zx.platform.isServer()) {
        const Httpz = @import("server_httpz");
        const httpz = try Httpz.Backend(void).init(init.io, zx.allocator, app.config, {}, init);
        app.server = httpz.server();
    }
    try app.start();
}

pub const std_options = zx.std_options;

pub const config = .{
    .csr = false,
};
