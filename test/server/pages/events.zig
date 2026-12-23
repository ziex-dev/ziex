const std = @import("std");
const zx = @import("zx");
pub const shared = @import("shared.zig");

// Registers a handler declared in a plain .zig file.
pub const onShared = shared.onShared;

pub const src = struct {
    pub const ping = pingSrc();
    pub const inc = incSrc();
    pub const dec = decSrc();
    pub const label = labelSrc();

    fn pingSrc() std.lang.SourceLocation {
        return @src();
    }
    fn incSrc() std.lang.SourceLocation {
        return @src();
    }
    fn decSrc() std.lang.SourceLocation {
        return @src();
    }
    fn labelSrc() std.lang.SourceLocation {
        return @src();
    }
};

/// Observed handler invocations, reset by tests between cases.
pub const calls = struct {
    pub var ping: u32 = 0;
    pub var inc: u32 = 0;
    pub var dec: u32 = 0;
    pub var label: u32 = 0;
    pub var last_value_buf: [256]u8 = undefined;
    pub var last_value_len: ?usize = null;
    pub var last_kind: ?zx.event.Kind = null;

    pub fn reset() void {
        ping = 0;
        inc = 0;
        dec = 0;
        label = 0;
        last_value_len = null;
        last_kind = null;
    }

    pub fn lastValue() ?[]const u8 {
        const len = last_value_len orelse return null;
        return last_value_buf[0..len];
    }

    fn recordValue(value: ?[]const u8) void {
        const v = value orelse {
            last_value_len = null;
            return;
        };
        const len = @min(v.len, last_value_buf.len);
        @memcpy(last_value_buf[0..len], v[0..len]);
        last_value_len = len;
    }
};

pub fn Page(page: zx.Page) zx.Component {
    var _zx = zx.x.allocInit(page.arena, .{ .src = @src() });
    return _zx.ele(.main, .{
        .allocator = page.arena,
        .children = _zx.chs(.{
            _zx.cmp(Ping, .{ .src = @src() }, .{ .name = "Ping" }, .{}),
            _zx.cmp(Counter, .{ .src = @src() }, .{ .name = "Counter" }, .{}),
            _zx.cmp(Shared, .{ .src = @src() }, .{ .name = "Shared" }, .{}),
        }),
    });
}

pub fn Ping(allocator: zx.Allocator, hooks: *zx.Hooks) zx.Component {
    var _zx = zx.x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(.button, .{
        .allocator = allocator,
        .attributes = _zx.attrs(.{
            _zx.attr(src.ping, "onclick", hooks.bind(onPing, .{})),
        }),
        .children = _zx.chs(.{_zx.txt("Ping")}),
    });
}

pub fn Shared(allocator: zx.Allocator, hooks: *zx.Hooks) zx.Component {
    var _zx = zx.x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(.button, .{
        .allocator = allocator,
        .attributes = _zx.attrs(.{
            _zx.attr(@src(), "onclick", hooks.bind(shared.onShared, .{})),
        }),
        .children = _zx.chs(.{_zx.txt("Shared")}),
    });
}

pub fn Counter(allocator: zx.Allocator, hooks: *zx.Hooks) zx.Component {
    const count = hooks.state(i32, 0);
    const text = hooks.state([]const u8, "initial");
    var _zx = zx.x.allocInit(allocator, .{ .src = @src() });
    return _zx.ele(.div, .{
        .allocator = allocator,
        .children = _zx.chs(.{
            _zx.ele(.button, .{
                .attributes = _zx.attrs(.{
                    _zx.attr(src.inc, "onclick", hooks.bind(onInc, .{count})),
                }),
                .children = _zx.chs(.{ _zx.txt("+ "), _zx.expr(count) }),
            }),
            _zx.ele(.button, .{
                .attributes = _zx.attrs(.{
                    _zx.attr(src.dec, "onclick", hooks.bind(onDec, .{count})),
                }),
                .children = _zx.chs(.{_zx.txt("-")}),
            }),
            _zx.ele(.input, .{
                .attributes = _zx.attrs(.{
                    _zx.attr(src.label, "oninput", hooks.bind(onLabel, .{ count, text })),
                }),
            }),
            _zx.ele(.span, .{
                .children = _zx.chs(.{_zx.expr(text)}),
            }),
        }),
    });
}

pub fn onPing(e: *zx.server.Event) void {
    calls.ping += 1;
    calls.recordValue(e.value());
}

pub fn onKey(e: zx.server.Event.Keyboard) void {
    calls.ping += 1;
    calls.last_kind = e.kind;
    calls.recordValue(e.dom.key);
}

pub fn onMove(e: *zx.server.Event.Of(struct { x: i32, y: i32 }), c: *zx.State(i32)) void {
    c.set(e.dom.x + e.dom.y);
}

pub fn onInc(_: *zx.server.Event, c: *zx.State(i32)) void {
    calls.inc += 1;
    c.set(c.get() + 1);
}

pub fn onDec(_: *zx.server.Event, c: *zx.State(i32)) void {
    calls.dec += 1;
    c.set(c.get() - 1);
}

// Leaves the first state untouched and writes the event value into the second.
pub fn onLabel(e: *zx.server.Event, _: *zx.State(i32), text: *zx.State([]const u8)) void {
    calls.label += 1;
    calls.recordValue(e.value());
    text.set(e.value() orelse "");
}

// Answers with what only the request knows.
pub fn onVisitor(e: *zx.server.Event, text: *zx.State([]const u8)) void {
    text.set(e.request.cookies.get("visitor") orelse "nobody");
    e.response.headers.set("X-Path", e.request.pathname);
}

pub fn onVisitorKey(e: zx.server.Event.Keyboard, text: *zx.State([]const u8)) void {
    text.set(e.request.cookies.get("visitor") orelse "nobody");
}

// Sets a state without being sent its value; "none" leaves it alone.
pub fn onSetter(e: *zx.server.Event, count: u32, text: zx.State([]const u8).Setter, total: *zx.State(u32)) void {
    const value = e.value() orelse "";
    if (!std.mem.eql(u8, value, "none")) text.set(value);
    total.set(count + 1);
}

pub const options: zx.Page.Options = .{
    .methods = &.{ .GET, .POST },
};
