# server-httpz

[httpz](https://github.com/ziex-dev/httpz) as the server backend of a [Ziex](https://ziex.dev) app, instead of the default one built on `std`.

It ships inside the `ziex` package, so there is nothing else to fetch.

```zig
// build.zig, after `var zx = try ziex.init(b, app_exe, .{ ... });`
const ziex_dep = b.dependency("ziex", .{});
const httpz = ziex_dep.builder.dependency("server_httpz", .{ .target = target, .optimize = optimize }).module("server_httpz");
httpz.addImport("zx", zx.zx_module);
zx.platform(.server).?.addImport("server_httpz", httpz);
```

```zig
// app/main.zig
pub fn main(init: zx.Init) !void {
    var app = try zx.App.init(init, zx.allocator, .{}, {});
    defer app.deinit();

    // main.zig is also compiled for the browser, which has no server, and this backend does not run on the edge.
    if (comptime zx.platform.isServer() and !zx.platform.isWasmServer()) {
        const Httpz = @import("server_httpz");
        const httpz = try Httpz.Backend(void).init(init.io, zx.allocator, app.config, {}, init);
        app.server = httpz.server();
    }
    try app.start();
}
```

An app with a context passes its type to `Backend` and the value in place of `{}`.

Two settings work only with this backend: `server.unix_path`, and `server.websocket.compression`, which accepts compressed messages but never compresses the ones it sends.
