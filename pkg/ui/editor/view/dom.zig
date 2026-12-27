// The little of the DOM the editor uses. On a server nothing happens and nothing is found.
const std = @import("std");
const zx = @import("zx");
pub const js = zx.client.js;
pub const gpa = zx.allocator;

pub const Rect = struct {
    left: f64 = 0,
    top: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,

    pub fn right(self: Rect) f64 {
        return self.left + self.width;
    }

    pub fn bottom(self: Rect) f64 {
        return self.top + self.height;
    }
};

// A handle to a node; released with `deinit`, which leaves it on the page.
pub const Element = struct {
    h: js.Value,

    pub fn object(self: Element) js.Object {
        return .{ .value = self.h };
    }

    pub fn create(tag: []const u8, class: []const u8) Element {
        const doc = document();
        defer doc.deinit();
        const o = doc.call(js.Object, "createElement", .{tag}) catch return .{ .h = .undefined };
        const el: Element = .{ .h = o.value };
        if (class.len > 0) el.set("className", class);
        return el;
    }

    // Made and put at the end of `self`.
    pub fn add(self: Element, tag: []const u8, class: []const u8) Element {
        const el = create(tag, class);
        self.append(el);
        return el;
    }

    pub fn deinit(self: Element) void {
        self.h.deinit();
    }

    pub fn set(self: Element, name: []const u8, value: anytype) void {
        self.object().set(name, value) catch {};
    }

    pub fn call(self: Element, name: []const u8, args: anytype) void {
        self.object().call(void, name, args) catch {};
    }

    pub fn number(self: Element, name: []const u8) f64 {
        return self.object().get(f64, name) catch 0;
    }

    pub fn string(self: Element, a: std.mem.Allocator, name: []const u8) []const u8 {
        return self.object().getAlloc(js.String, a, name) catch "";
    }

    pub fn html(self: Element, text: []const u8) void {
        self.set("innerHTML", text);
    }

    pub fn attr(self: Element, name: []const u8, value: []const u8) void {
        self.call("setAttribute", .{ name, value });
    }

    pub fn dropAttr(self: Element, name: []const u8) void {
        self.call("removeAttribute", .{name});
    }

    // An attribute of the nearest element around it that has one.
    pub fn closestAttr(self: Element, a: std.mem.Allocator, comptime name: []const u8) ?[]const u8 {
        const el = self.closest("[" ++ name ++ "]") orelse return null;
        defer el.deinit();
        return el.object().callAlloc(js.String, a, "getAttribute", .{name}) catch null;
    }

    pub fn closest(self: Element, selector: []const u8) ?Element {
        const found = self.object().call(?js.Object, "closest", .{selector}) catch null;
        return .{ .h = (found orelse return null).value };
    }

    pub fn toggle(self: Element, class: []const u8, on: bool) void {
        const list = self.object().get(js.Object, "classList") catch return;
        defer list.deinit();
        list.call(void, if (on) "add" else "remove", .{class}) catch {};
    }

    pub fn style(self: Element, name: []const u8, value: []const u8) void {
        const s = self.object().get(js.Object, "style") catch return;
        defer s.deinit();
        s.call(void, "setProperty", .{ name, value }) catch {};
    }

    pub fn px(self: Element, name: []const u8, value: f64) void {
        var buf: [40]u8 = undefined;
        self.style(name, std.mem.print(&buf, "{d:.2}px", .{value}) catch return);
    }

    pub fn append(self: Element, child: Element) void {
        self.call("appendChild", .{child});
    }

    pub fn remove(self: Element) void {
        self.call("remove", .{});
    }

    pub fn contains(self: Element, node: js.Value) bool {
        return self.object().call(bool, "contains", .{node}) catch false;
    }

    pub fn focus(self: Element) void {
        self.call("focus", .{.{ .preventScroll = true }});
    }

    pub fn isFocused(self: Element) bool {
        const doc = document();
        defer doc.deinit();
        const active = (doc.get(?js.Object, "activeElement") catch null) orelse return false;
        defer active.deinit();
        return self.contains(active.value);
    }

    pub fn rect(self: Element) Rect {
        return rectOf(self.object());
    }
};

// Of an element or a range.
pub fn rectOf(o: js.Object) Rect {
    const r = o.call(js.Object, "getBoundingClientRect", .{}) catch return .{};
    defer r.deinit();
    const el: Element = .{ .h = r.value };
    return .{ .left = el.number("left"), .top = el.number("top"), .width = el.number("width"), .height = el.number("height") };
}

pub fn document() js.Object {
    return js.global.get(js.Object, "document") catch .{ .value = .undefined };
}

pub fn window() Element {
    return .{ .h = .global };
}

pub fn now() f64 {
    const p = js.global.get(js.Object, "performance") catch return 0;
    defer p.deinit();
    return p.call(f64, "now", .{}) catch 0;
}

pub fn isMac(a: std.mem.Allocator) bool {
    const nav = js.global.get(js.Object, "navigator") catch return false;
    defer nav.deinit();
    const name = nav.getAlloc(js.String, a, "platform") catch return false;
    return std.mem.startsWith(u8, name, "Mac") or std.mem.startsWith(u8, name, "iP");
}

pub const Event = struct {
    h: js.Value,

    pub fn object(self: Event) js.Object {
        return .{ .value = self.h };
    }

    pub fn flag(self: Event, name: []const u8) bool {
        return self.object().get(bool, name) catch false;
    }

    pub fn number(self: Event, name: []const u8) f64 {
        return self.object().get(f64, name) catch 0;
    }

    pub fn string(self: Event, a: std.mem.Allocator, name: []const u8) []const u8 {
        return self.object().getAlloc(js.String, a, name) catch "";
    }

    pub fn prevent(self: Event) void {
        self.object().call(void, "preventDefault", .{}) catch {};
    }

    pub fn stop(self: Event) void {
        self.object().call(void, "stopPropagation", .{}) catch {};
    }

    // Released by the caller; a text's element if it's on one.
    pub fn target(self: Event) ?Element {
        const o = (self.object().get(?js.Object, "target") catch null) orelse return null;
        if ((o.get(f64, "nodeType") catch 1) == 1) return .{ .h = o.value };
        defer o.deinit();
        const parent = o.get(?js.Object, "parentElement") catch null;
        return .{ .h = (parent orelse return null).value };
    }
};

// Event listeners to take off together.
pub const Listeners = struct {
    const Entry = struct { target: js.Value, type: []const u8, callback: js.Callback, capture: bool };

    list: std.ArrayList(Entry) = .empty,

    pub const Options = struct { capture: bool = false, passive: bool = false };

    // `event` is a literal, as it's kept.
    pub fn on(self: *Listeners, target: Element, event: []const u8, ctx: anytype, comptime f: fn (@TypeOf(ctx), Event) void, o: Options) void {
        const callback: js.Callback = .bind(ctx, struct {
            fn call(c: @TypeOf(ctx), args: []const js.Value) void {
                if (args.len > 0) f(c, .{ .h = args[0] });
            }
        }.call, .{});
        self.list.append(gpa, .{ .target = target.h.dup(), .type = event, .callback = callback, .capture = o.capture }) catch return callback.release();
        target.call("addEventListener", .{ event, callback, .{ .capture = o.capture, .passive = o.passive } });
    }

    pub fn deinit(self: *Listeners) void {
        for (self.list.items) |e| {
            const target: Element = .{ .h = e.target };
            target.call("removeEventListener", .{ e.type, e.callback, .{ .capture = e.capture } });
            target.deinit();
            e.callback.release();
        }
        self.list.deinit(gpa);
    }
};

// Calls `f` once, some time after it was last asked to. Has to stay where it is while running.
pub fn Timer(comptime Owner: type, comptime f: fn (*Owner) void) type {
    return struct {
        const Self = @This();

        owner: *Owner = undefined,
        callback: ?js.Callback = null,
        id: f64 = 0,

        pub fn start(self: *Self, owner: *Owner, ms: f64) void {
            self.stop();
            self.owner = owner;
            self.callback = .bind(self, fire, .{});
            self.id = js.global.call(f64, "setTimeout", .{ self.callback.?, ms }) catch 0;
        }

        fn fire(self: *Self, _: []const js.Value) void {
            if (self.callback) |c| c.release();
            self.callback = null;
            f(self.owner);
        }

        pub fn stop(self: *Self) void {
            const c = self.callback orelse return;
            js.global.call(void, "clearTimeout", .{self.id}) catch {};
            c.release();
            self.callback = null;
        }

        pub fn running(self: *const Self) bool {
            return self.callback != null;
        }
    };
}
