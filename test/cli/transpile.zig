const std = @import("std");
const testing = std.testing;
const io = testing.io;

const page =
    \\pub fn Page(ctx: zx.Page) zx.Component {
    \\    return (<main @allocator={ctx.arena}><Card /></main>);
    \\}
    \\const Card = @import("../card.zx").Card;
    \\const text = @embedFile("note.txt");
    \\const zx = @import("zx");
;
const card =
    \\pub fn Card(allocator: zx.Allocator) zx.Component {
    \\    return (<p @allocator={allocator}>{@import("util.zig").greeting}</p>);
    \\}
    \\const zx = @import("zx");
;

const App = struct {
    tmp: testing.TmpDir,

    fn init() !App {
        var app: App = .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
        errdefer app.deinit();
        try app.write("app/pages/page.zx", page);
        try app.write("app/pages/note.txt", "note");
        try app.write("app/pages/blog/[id]/page.zx", "pub fn Page(ctx: zx.Page) zx.Component {\n    return (<p @allocator={ctx.arena}>post</p>);\n}\nconst zx = @import(\"zx\");\n");
        try app.write("app/card.zx", card);
        try app.write("app/util.zig", "pub const greeting = \"hi\";\n");
        try app.write("app/unused.zx", card);
        return app;
    }

    fn deinit(app: *App) void {
        app.tmp.cleanup();
    }

    fn write(app: *App, path: []const u8, contents: []const u8) !void {
        try app.tmp.dir.createDirPath(io, std.Io.Dir.path.dirname(path).?);
        try app.tmp.dir.writeFile(io, .{ .sub_path = path, .data = contents });
    }

    fn transpile(app: *App, path: []const u8, options: struct { prune: bool = true, map: []const u8 = "none", out: []const u8 = "out" }) !void {
        const gpa = testing.allocator;
        const root = try std.Io.Dir.path.join(gpa, &.{ ".zig-cache", "tmp", &app.tmp.sub_path });
        defer gpa.free(root);
        const source = try std.Io.Dir.path.join(gpa, &.{ root, path });
        defer gpa.free(source);
        const outdir = try std.Io.Dir.path.join(gpa, &.{ root, options.out });
        defer gpa.free(outdir);

        const result = try std.process.run(gpa, io, .{ .argv = &.{
            @import("cli_path").zx, "transpile",
            source,                 "--outdir",
            outdir,                 "--map",
            options.map,            if (options.prune) "--prune" else "--no-prune",
        } });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        errdefer std.debug.print("{s}\n", .{result.stderr});
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    }

    fn exists(app: *App, path: []const u8) bool {
        app.tmp.dir.access(io, path, .{}) catch return false;
        return true;
    }

    fn contains(app: *App, path: []const u8, needle: []const u8) !bool {
        const contents = try app.tmp.dir.readFileAlloc(io, path, testing.allocator, .unlimited);
        defer testing.allocator.free(contents);
        return std.mem.find(u8, contents, needle) != null;
    }

    fn expectContains(app: *App, path: []const u8, needle: []const u8) !void {
        if (!try app.contains(path, needle)) {
            const contents = try app.tmp.dir.readFileAlloc(io, path, testing.allocator, .unlimited);
            defer testing.allocator.free(contents);
            std.debug.print("no '{s}' in {s}:\n{s}\n", .{ needle, path, contents });
            return error.TestUnexpectedResult;
        }
    }
};

test "transpile writes what the routes reach" {
    var app: App = try .init();
    defer app.deinit();
    try app.transpile("app", .{});

    for ([_][]const u8{ "pages/page.zig", "pages/note.txt", "pages/blog/[id]/page.zig", "card.zig", "util.zig" }) |path| {
        const out = try std.mem.concat(testing.allocator, u8, &.{ "out/", path });
        defer testing.allocator.free(out);
        try testing.expect(app.exists(out));
    }
    try testing.expect(!app.exists("out/unused.zig"));
    try app.expectContains("out/__$app.zig", ".path = \"/blog/:id\"");
    try app.expectContains("out/__$app.zig", ".{ \"card.zig\", @import(\"card.zig\"), false },");
}

test "the browser's app file leaves out pages without client components" {
    var app: App = try .init();
    defer app.deinit();
    try app.transpile("app", .{});
    try app.expectContains("out/__$app.client.zig", "pub const modules = .{};");

    try app.write("app/pages/blog/[id]/page.zx",
        \\pub fn Page(ctx: zx.Page) zx.Component {
        \\    return (<Counter @allocator={ctx.arena} @client />);
        \\}
        \\pub const Counter = @import("../../../card.zx").Card;
        \\const zx = @import("zx");
    );
    try app.transpile("app", .{});
    try app.expectContains("out/__$app.client.zig", ".{ \"card.zig\", @import(\"card.zig\"), false },");
    try app.expectContains("out/__$app.client.zig", ".{ \"pages/blog/[id]/page.zig\", @import(\"pages/blog/[id]/page.zig\"), true },");
    try testing.expect(!try app.contains("out/__$app.client.zig", "\"pages/page.zig\""));
}

const counter =
    \\const Counter = @This();
    \\const zx = @import("zx");
    \\pub fn render(_: Counter, allocator: zx.Allocator) zx.Component {
    \\    return (<p @allocator={allocator}>0</p>);
    \\}
;

test "a file that is a client component is imported from where it is" {
    var app: App = try .init();
    defer app.deinit();
    try app.write("app/Counter.zx", counter);
    try app.write("app/pages/page.zx",
        \\pub fn Page(ctx: zx.Page) zx.Component {
        \\    return (<main @allocator={ctx.arena}><Counter @client /><Card @client /></main>);
        \\}
        \\const Counter = @import("../Counter.zx");
        \\pub const Card = @import("../card.zx").Card;
        \\const zx = @import("zx");
    );
    try app.transpile("app", .{});
    try app.expectContains("out/__$app.client.zig", "ComponentMeta.init(@import(\"Counter.zig\")),");
    try app.expectContains("out/__$app.client.zig", "ComponentMeta.init(@import(\"pages/page.zig\").Card),");
}

test "a module's client component file is found through its public import" {
    var app: App = try .init();
    defer app.deinit();
    try app.write("lib/Counter.zx", counter);
    try app.write("lib/panel.zx",
        \\pub fn Panel(allocator: zx.Allocator) zx.Component {
        \\    return (<div @allocator={allocator}><Counter @client /></div>);
        \\}
        \\const Counter = @import("Counter.zx");
        \\const zx = @import("zx");
    );
    try app.write("lib/root.zx",
        \\pub const panel = @import("panel.zx");
        \\pub const Count = @import("Counter.zx");
    );
    try app.transpile("lib/root.zx", .{});
    try app.expectContains("out/__$app.client.zon", ".decl = \"Count\"");
}

test "an app may have its own app.zig" {
    var app: App = try .init();
    defer app.deinit();
    try app.write("app/app.zig", "pub const title = \"Mine\";\n");
    try app.write("app/pages/page.zx",
        \\pub fn Page(ctx: zx.Page) zx.Component {
        \\    return (<h1 @allocator={ctx.arena}>{app.title}</h1>);
        \\}
        \\const app = @import("../app.zig");
        \\const zx = @import("zx");
    );
    try app.transpile("app", .{});
    try app.expectContains("out/app.zig", "Mine");
}

test "a folder without a page keeps its layout but isn't a route path" {
    var app: App = try .init();
    defer app.deinit();
    try app.write("app/pages/docs/layout.zx",
        \\pub fn Layout(ctx: zx.Layout, children: zx.Component) zx.Component {
        \\    return (<main @allocator={ctx.arena}>{children}</main>);
        \\}
        \\const zx = @import("zx");
    );
    try app.write("app/pages/docs/intro/page.zx", "pub fn Page(ctx: zx.Page) zx.Component {\n    return (<p @allocator={ctx.arena}>intro</p>);\n}\nconst zx = @import(\"zx\");\n");
    try app.transpile("app", .{});
    try app.expectContains("out/__$app.zig", ".layout = @import(\"pages/docs/layout.zig\")");
    try app.expectContains("out/__$app.zig", "@\"/docs/intro\",");
    try testing.expect(!try app.contains("out/__$app.zig", "@\"/docs\","));
}

test "two builds may prune the same directory at once" {
    var app: App = try .init();
    defer app.deinit();
    for (0..5) |_| {
        for (0..200) |i| {
            var buf: [64]u8 = undefined;
            try app.write(try std.mem.print(&buf, "out/stale/{d}/file.txt", .{i}), "");
        }
        var group: std.Io.Group = .init;
        defer group.cancel(io);
        var failed: std.atomic.Value(bool) = .init(false);
        for (0..2) |_| try group.concurrent(io, struct {
            fn run(a: *App, f: *std.atomic.Value(bool)) void {
                a.transpile("app", .{}) catch f.store(true, .release);
            }
        }.run, .{ &app, &failed });
        try group.await(io);
        try testing.expect(!failed.load(.acquire));
        try testing.expect(!app.exists("out/stale"));
        try testing.expect(app.exists("out/pages/page.zig"));
    }
}

test "transpile leaves unchanged files alone and prunes stale ones" {
    var app: App = try .init();
    defer app.deinit();
    try app.transpile("app", .{});
    const before = try app.tmp.dir.statFile(io, "out/card.zig", .{});

    try app.write("out/mine.txt", "");
    try app.tmp.dir.deleteFile(io, "app/pages/blog/[id]/page.zx");
    try app.transpile("app", .{ .prune = false });
    try testing.expect(app.exists("out/mine.txt"));

    try app.transpile("app", .{});
    try testing.expect(!app.exists("out/mine.txt"));
    try testing.expect(!app.exists("out/pages/blog"));
    const after = try app.tmp.dir.statFile(io, "out/card.zig", .{});
    try testing.expectEqual(before.mtime, after.mtime);
}

test "transpile follows an edit and its undo" {
    var app: App = try .init();
    defer app.deinit();
    try app.transpile("app", .{});
    try app.write("app/util.zig", "pub const greeting = \"bye\";\n");
    try app.transpile("app", .{});
    try app.expectContains("out/util.zig", "bye");
    try app.write("app/util.zig", "pub const greeting = \"hi\";\n");
    try app.transpile("app", .{});
    try app.expectContains("out/util.zig", "hi");
}

test "transpile reports a broken page when the app compiles" {
    var app: App = try .init();
    defer app.deinit();
    try app.write("app/pages/about/page.mdzx", "---\npub fn render() void {}\n---\n\n# About\n");
    try app.transpile("app", .{});
    try app.expectContains("out/pages/about/page.zig", "@compileError");
    try app.expectContains("out/__$app.zig", "@import(\"pages/about/page.zig\")");
}

test "transpile keeps the imports of one file inside its directory" {
    var app: App = try .init();
    defer app.deinit();
    try app.transpile("app/card.zx", .{ .map = "inline" });
    try testing.expect(app.exists("out/util.zig"));
    try app.expectContains("out/card.zig", "ziex-map");
    try app.expectContains("out/__$app.client.zon", ".{}");

    try app.transpile("app/pages/page.zx", .{});
    try testing.expect(app.exists("out/page.zig"));
    try testing.expect(!app.exists("card.zig"));
}

test "diagnose moves an error in a component's props to its element" {
    const gpa = testing.allocator;
    var app: App = try .init();
    defer app.deinit();
    try app.transpile("app", .{ .map = "inline", .out = "ziex/ab/tnsn" });

    const generated = try app.tmp.dir.readFileAlloc(io, "ziex/ab/tnsn/pages/page.zig", gpa, .unlimited);
    defer gpa.free(generated);
    const call = std.mem.find(u8, generated, "_zx.cmp(").? + "_zx.cmp".len;
    const line = std.mem.countScalar(u8, generated[0..call], '\n') + 1;
    const col = call - std.mem.findScalarLast(u8, generated[0..call], '\n').?;

    const log = try gpa.print(
        \\/lib/src/x.zig:9:27: error: no field named 'titel' in struct 'card.Props'
        \\/lib/src/x.zig:5:52: note: called at comptime here
        \\.zig-cache/tmp/{s}/ziex/ab/tnsn/pages/page.zig:{d}:{d}: note: generic function instantiated here
        \\
    , .{ &app.tmp.sub_path, line, col });
    defer gpa.free(log);
    try app.write("logs/build.txt", log);
    var stdin = try app.tmp.dir.openFile(io, "logs/build.txt", .{});
    defer stdin.close(io);

    var out = try app.tmp.dir.createFile(io, "logs/out.txt", .{});
    defer out.close(io);
    var child = try std.process.spawn(io, .{
        .argv = &.{ @import("cli_path").zx, "diagnose", "--format", "zig" },
        .stdin = .{ .file = stdin },
        .stdout = .{ .file = out },
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    try app.expectContains("logs/out.txt", "page.zx:2:42: error: no field named 'titel' in struct 'card.Props'");
    try testing.expect(!try app.contains("logs/out.txt", "x.zig"));
}
