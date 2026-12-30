const std = @import("std");
const zx = @import("zx");

const render = zx.server.render;
const gpa = std.testing.allocator;
const io = std.testing.io;

const Sink = struct {
    out: std.ArrayList(u8) = .empty,
    writes: usize = 0,
    fail: bool = false,

    fn write(s: *Sink, bytes: []const u8) anyerror!void {
        s.writes += 1;
        if (s.fail) return error.BrokenPipe;
        try s.out.appendSlice(gpa, bytes);
    }

    fn deinit(s: *Sink) void {
        s.out.deinit(gpa);
    }
};

fn wait(ms: i64) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

const TickerProps = struct { steps: u32, pause: i64 };

// Flushes "0".."steps-1", pausing `pause` ms between each, then renders "done".
fn Ticker(allocator: zx.Allocator, hooks: *zx.Hooks, props: TickerProps) zx.Component {
    var x = zx.x.allocInit(allocator, .{});
    const digits = "0123456789";
    for (0..props.steps) |i| {
        hooks.flush(x.txt(digits[i .. i + 1]));
        // sleep(0) still takes a ~15ms timer tick on Windows, enough to escape the throttle
        if (props.pause > 0) wait(props.pause);
    }
    return x.txt("done");
}

fn section(arena: std.mem.Allocator, id: u32, steps: u32, pause: i64) render.AsyncComponent {
    var x = zx.x.allocInit(arena, .{});
    return .{ .id = id, .component = x.cmp(Ticker, .{}, .{ .steps = steps, .pause = pause }) };
}

test "partial flushes precede the final script" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var sink: Sink = .{};
    defer sink.deinit();

    render.streamAsync(io, gpa, &.{section(arena.allocator(), 7, 2, 60)}, &sink, Sink.write);

    try std.testing.expectEqualStrings(
        "<template for=\"s7\"><?start name=\"s7\">0<?end></template><!----><template for=\"s7\"><?start name=\"s7\">1<?end></template><!----><template for=\"s7\">done</template><!---->",
        sink.out.items,
    );
}

test "rapid flushes are throttled" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var sink: Sink = .{};
    defer sink.deinit();

    render.streamAsync(io, gpa, &.{section(arena.allocator(), 1, 5, 0)}, &sink, Sink.write);

    try std.testing.expectEqualStrings("<template for=\"s1\"><?start name=\"s1\">0<?end></template><!----><template for=\"s1\">done</template><!---->", sink.out.items);
}

test "sections render in parallel" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var sink: Sink = .{};
    defer sink.deinit();

    const a = arena.allocator();
    const start = std.Io.Timestamp.now(io, .awake);
    render.streamAsync(io, gpa, &.{ section(a, 0, 1, 150), section(a, 1, 1, 150), section(a, 2, 1, 150) }, &sink, Sink.write);
    const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();

    for ([_][]const u8{ "<template for=\"s0\">done</template><!---->", "<template for=\"s1\">done</template><!---->", "<template for=\"s2\">done</template><!---->" }) |final| {
        try std.testing.expect(std.mem.find(u8, sink.out.items, final) != null);
    }
    try std.testing.expect(elapsed < 400);
}

test "a failed write stops further output" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var sink: Sink = .{ .fail = true };
    defer sink.deinit();

    render.streamAsync(io, gpa, &.{section(arena.allocator(), 3, 3, 60)}, &sink, Sink.write);

    try std.testing.expectEqual(@as(usize, 1), sink.writes);
}

test "flush outside a section is a no-op" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var x = zx.x.allocInit(arena.allocator(), .{});

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try x.cmp(Ticker, .{}, TickerProps{ .steps = 2, .pause = 0 }).render(&out.writer, .{});
    try std.testing.expectEqualStrings("done", out.written());
}

var seen_io: ?std.Io = null;

fn IoProbe(_: zx.Allocator, render_io: std.Io) zx.Component {
    seen_io = render_io;
    return .none;
}

test "render hands its io to components that take one" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var x = zx.x.allocInit(arena.allocator(), .{});
    seen_io = null;

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try x.cmp(IoProbe, .{}, .{}).render(&out.writer, .{ .io = io });
    try std.testing.expectEqual(io.userdata, seen_io.?.userdata);
}

test "async sections hand the stream io to component contexts" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var x = zx.x.allocInit(arena.allocator(), .{});
    var sink: Sink = .{};
    defer sink.deinit();
    seen_io = null;

    render.streamAsync(io, gpa, &.{.{ .id = 0, .component = x.cmp(IoProbe, .{}, .{}) }}, &sink, Sink.write);
    try std.testing.expectEqual(io.userdata, seen_io.?.userdata);
}

test "islands render with the render io" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var x = zx.x.allocInit(arena.allocator(), .{});
    seen_io = null;

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const island = x.cmp(IoProbe, .{ .name = "IoProbe", .client = .{ .name = "IoProbe", .id = "p" } }, .{});
    try island.render(&out.writer, .{ .io = io });
    try std.testing.expectEqual(io.userdata, seen_io.?.userdata);
}

test "without a render io, component contexts get std.Io.failing" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var x = zx.x.allocInit(arena.allocator(), .{});
    seen_io = null;

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try x.cmp(IoProbe, .{}, .{}).render(&out.writer, .{});
    try std.testing.expectEqual(std.Io.failing.vtable, seen_io.?.vtable);
}

fn streamed(arena: std.mem.Allocator, component: zx.Component) !struct { []const u8, []const u8 } {
    var shell: std.Io.Writer.Allocating = .init(arena);
    const sections = try component.stream(arena, &shell.writer, .{ .io = io });
    var sink: Sink = .{};
    defer sink.deinit();
    render.streamAsync(io, gpa, sections, &sink, Sink.write);
    return .{ shell.written(), try arena.dupe(u8, sink.out.items) };
}

test "a component with @async is a section of its own" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var x = zx.x.allocInit(a, .{});
    const page = x.ele(.main, .{ .children = x.chs(.{
        x.cmpAsync(Ticker, .{ .name = "Ticker" }, .{ .async = .stream, .fallback = x.ptr(x.txt("wait")) }, .{ .steps = 0, .pause = 0 }),
        x.cmpAsync(Ticker, .{ .name = "Ticker" }, .{ .fallback = x.ptr(x.txt("unused")) }, .{ .steps = 0, .pause = 0 }),
    }) });

    const shell, const rest = try streamed(a, page);
    try std.testing.expectEqualStrings("<main><?start name=\"s0\">wait<?end>done</main>", shell);
    try std.testing.expectEqualStrings("<template for=\"s0\">done</template><!---->", rest);

    // Without streaming, in place.
    var out: std.Io.Writer.Allocating = .init(a);
    try page.render(&out.writer, .{ .io = io });
    try std.testing.expectEqualStrings("<main>donedone</main>", out.written());
}

test "@async and @client: the island arrives with its markers" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var x = zx.x.allocInit(a, .{});
    const island = x.cmpAsync(Ticker, .{ .name = "Ticker", .client = .{ .name = "Ticker", .id = "t" } }, .{ .async = .stream }, .{ .steps = 0, .pause = 0 });
    const shell, const rest = try streamed(a, island);
    try std.testing.expectEqualStrings("<?start name=\"s0\"><?end>", shell);
    try std.testing.expectEqualStrings("<template for=\"s0\"><!--$t [0,0]-->done<!--/$t--></template><!---->", rest);
}

test "@async and @caching: the section's HTML is kept" {
    const previous = zx.cache;
    zx.cache = try .init(gpa, io, null, .{});
    defer {
        zx.cache.deinit();
        zx.cache = previous;
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var x = zx.x.allocInit(a, .{});
    const component = x.cmpAsync(Ticker, .{ .name = "Ticker", .caching = .tag("60s:ticker") }, .{ .async = .stream }, .{ .steps = 0, .pause = 0 });
    const first = try streamed(a, component);
    try std.testing.expectEqualStrings("done", (try zx.cache.components().get(a, "ticker")).?);
    const second = try streamed(a, component);
    try std.testing.expectEqualStrings(first[0], second[0]);
    try std.testing.expectEqualStrings(first[1], second[1]);
}
