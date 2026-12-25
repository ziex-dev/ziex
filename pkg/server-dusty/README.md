# server-dusty

[dusty](https://github.com/lalinsky/dusty) as the server backend of a [Ziex](https://ziex.dev) app, instead of the default one built on `std`.

It ships inside the `ziex` package, so there is nothing else to fetch.

```zig
// build.zig, after `var zx = try ziex.init(b, app_exe, .{ ... });`
const ziex_dep = b.dependency("ziex", .{});
const dusty_dep = ziex_dep.builder.dependency("server_dusty", .{ .target = target, .optimize = optimize, .zio = true });
const dusty = dusty_dep.module("server_dusty");
dusty.addImport("zx", zx.zx_module);
const server = zx.platform(.server).?;
server.addImport("server_dusty", dusty);
server.addImport("zio", dusty_dep.module("zio"));
```

`.zio = true` runs it on the [zio](https://github.com/lalinsky/zio) event loop. Without it there is no `zio` module, and the app's own `init.io` is used.

```zig
// app/main.zig
pub fn main(init: zx.Init) !void {
    // main.zig is also compiled for the browser, which has no server, and this backend does not run on the edge.
    if (comptime zx.platform.isServer() and !zx.platform.isWasmServer()) {
        const zio = @import("zio");
        const Dusty = @import("server_dusty");

        const rt = try zio.Runtime.init(zx.allocator, .{});
        defer rt.deinit();

        var app = try zx.App.init(init, zx.allocator, .{ .io = rt.io() }, {});
        defer app.deinit();
        const dusty = try Dusty.Backend(void).init(rt.io(), zx.allocator, app.config, {}, init);
        app.server = dusty.server();
        return app.start();
    }

    var app = try zx.App.init(init, zx.allocator, .{}, {});
    defer app.deinit();
    try app.start();
}
```

An app with a context passes its type to `Backend` and the value in place of `{}`.
