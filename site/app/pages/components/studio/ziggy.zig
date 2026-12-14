// Ziggy on the studio camera, after the home page's crawler (pages/home/mascots.zig):
// walks the frame's top edge from outside, or its bottom edge from inside, and reacts
// to builds. A smaller one can walk a bar (the playground's output header).
const std = @import("std");
const zx = @import("zx");

const web = zx.client.web;
const js = zx.client.js;
const gpa = zx.allocator;

pub const Place = enum { top, bottom, bar };
pub const Which = enum { camera, bar };
pub const Mood = enum { building, success, failure, crash };

const src = "/assets/branding/mascots/ziggy/ziggy-animated.svg";
// Ziggy's artboard is 379 × 316; the feet touch the ground around (171, 294).
const aspect = 316.0 / 379.0;
const foot_x = 0.45;
const foot_y = 0.93;
const hug = 0.09;
const speed = 40.0;
const bar_speed = 24.0;
const bar_size = 24.0;
const stop_chance = 0.7;
const wave_chance = 0.75;
// How far round each bottom corner Ziggy walks, so it stays on the floor.
const floor_arc = std.math.pi / 4.0;

const Pose = enum {
    none,
    walking,
    looking,
    waving,

    fn class(p: Pose) []const u8 {
        return switch (p) {
            .none => "ziggy",
            .walking => "ziggy is-crawling",
            .looking => "ziggy is-looking",
            .waving => "ziggy is-looking is-waving",
        };
    }
};

const Feeling = enum { none, happy, worried, thinking };
const Step = struct { pose: Pose, ms: f64, feeling: Feeling = .none };
const Point = struct { x: f64, y: f64, a: f64, flat: bool };

const lines = struct {
    const building = [_][]const u8{ "Building…", "Compiling…", "Hmm, let me see…" };
    const success = [_][]const u8{ "Built in {s}!", "Woohoo! {s}", "Ship it! ({s})", "Looking good!" };
    const failure = [_][]const u8{ "Oops, it didn't build", "Uh oh, check the output", "Hmm, that's not right" };
    const crash = [_][]const u8{ "The server crashed!", "Yikes, it crashed" };
};
const confetti_colors = [_][]const u8{ "#4ade80", "#86efac", "#ff6b35", "#ffd23f", "#ffffff" };

const Layer = struct { el: web.Element, svg: web.Element };

const Routine = struct {
    steps: [4]Step,
    len: usize,
    i: usize = 0,
    start: f64,
    turn: ?struct { from: f64, to: f64 } = null,
};

const Path = struct {
    w: f64,
    h: f64,
    r: f64,
    arc: f64,
    flat: f64,
    place: Place,

    fn total(p: Path) f64 {
        return 2 * p.arc + p.flat;
    }

    fn corner(p: Path, cx: f64, cy: f64, deg: f64, a: f64) Point {
        const rad = deg * std.math.pi / 180;
        return .{ .x = cx + p.r * @cos(rad), .y = cy + p.r * @sin(rad), .a = a, .flat = false };
    }

    fn at(p: Path, s: f64) Point {
        const arc = if (p.arc > 0) p.arc else 1;
        switch (p.place) {
            // Over the top-left corner, along the top, down the top-right corner.
            .top => {
                if (s < p.arc) {
                    const deg = 180 + (s / arc) * 90;
                    return p.corner(p.r, p.r, deg, deg + 90);
                }
                if (s <= p.arc + p.flat) return .{ .x = p.r + s - p.arc, .y = 0, .a = 0, .flat = true };
                const deg = -90 + ((s - p.arc - p.flat) / arc) * 90;
                return p.corner(p.w - p.r, p.r, deg, deg + 90);
            },
            // On the floor inside the frame: a little way round each bottom corner.
            // A bar has no corners, only its floor.
            .bottom, .bar => {
                const span = floor_arc * 180 / std.math.pi;
                if (s < p.arc) {
                    const deg = 90 + span - (s / arc) * span;
                    return p.corner(p.r, p.h - p.r, deg, deg - 90);
                }
                if (s <= p.arc + p.flat) return .{ .x = p.r + s - p.arc, .y = p.h, .a = 0, .flat = true };
                const deg = 90 - ((s - p.arc - p.flat) / arc) * span;
                return p.corner(p.w - p.r, p.h - p.r, deg, deg - 90);
            },
        }
    }
};

var svg_text: ?[]u8 = null;
var svg_loading = false;
var prng: std.Random.DefaultPrng = .init(0x5eed);

fn random() f64 {
    return prng.random().float(f64);
}

fn pick(comptime T: type, xs: []const T) T {
    return xs[prng.random().uintLessThan(usize, xs.len)];
}

fn now() f64 {
    const perf = web.window().performance();
    defer perf.deinit();
    return perf.now();
}

pub const Ziggy = struct {
    box: web.HTMLElement,
    place: Place,
    alive: bool = false,
    layers: [2]?Layer = .{ null, null },
    bubble: ?web.HTMLElement = null,
    bubble_until: f64 = 0,
    s: f64 = -1,
    dir: f64 = 1,
    facing: f64 = 1,
    last: f64 = 0,
    raf: u32 = 0,
    routine: ?Routine = null,
    stop_at: ?f64 = null,
    was_flat: bool = true,
    reduced: bool = false,
    at_x: f64 = 0,
    at_y: f64 = 0,

    fn build(z: *Ziggy) void {
        const svg = svg_text orelse return;
        z.removeLayers();
        const doc = web.document();
        defer doc.deinit();
        if (z.bubble == null) {
            const b = doc.createElement("div", null).as(web.HTMLElement);
            b.setClassName("studio-ziggy-bubble");
            if (z.place == .bar) b.setAttribute("aria-hidden", "true") else b.setAttribute("role", "status");
            _ = z.box.appendChild(b);
            z.bubble = b;
        }
        const list = z.bubble.?.classList();
        defer list.deinit();
        _ = list.toggle("is-below", z.place == .top);
        _ = list.toggle("is-beside", z.place == .bar);

        // On top, only the near legs are drawn over the frame; the rest of Ziggy stays behind it.
        const names: []const []const u8 = if (z.place == .top) &.{ "back", "front" } else &.{"whole"};
        for (names, 0..) |name, i| {
            const el = doc.createElement("div", null);
            var buf: [64]u8 = undefined;
            el.setClassName(std.mem.print(&buf, "studio-ziggy studio-ziggy--{s}", .{name}) catch "studio-ziggy");
            if (std.mem.eql(u8, name, "front")) {
                el.setAttribute("aria-hidden", "true");
            } else {
                el.setAttribute("role", "img");
                el.setAttribute("aria-label", "Ziggy the Ziguana");
            }
            el.setInnerHTML(svg);
            const svg_el = el.firstElementChild() orelse el;
            svg_el.setAttribute("width", "100%");
            svg_el.setAttribute("height", "100%");
            el.addEventListener("click", .bind(z, onClick, .{}), null);
            _ = z.box.appendChild(el);
            z.layers[i] = .{ .el = el, .svg = svg_el };
        }
        z.setPose(z.walkPose(), .none);
        z.place_(z.path());
    }

    fn removeLayers(z: *Ziggy) void {
        for (&z.layers) |*slot| if (slot.*) |l| {
            l.el.remove();
            if (l.svg.h != l.el.h) l.svg.deinit();
            l.el.deinit();
            slot.* = null;
        };
    }

    fn destroy(z: *Ziggy) void {
        z.alive = false;
        web.window().cancelAnimationFrame(z.raf);
        z.removeLayers();
        if (z.bubble) |b| {
            b.remove();
            b.deinit();
            z.bubble = null;
        }
        z.box.deinit();
    }

    fn size(z: *Ziggy) f64 {
        if (z.place == .bar) return bar_size;
        const w: f64 = @floatFromInt(z.box.clientWidth());
        return @round(@min(64, @max(40, w * 0.16)));
    }

    fn path(z: *Ziggy) Path {
        const w: f64 = @floatFromInt(z.box.clientWidth());
        const h: f64 = @floatFromInt(z.box.clientHeight());
        const r = if (z.place == .bar) 0 else @min(frameRadius(z.box, w), w / 2, h / 2);
        const arc = if (z.place == .top) std.math.pi / 2.0 * r else floor_arc * r;
        return .{ .w = w, .h = h, .r = r, .arc = arc, .flat = @max(0, w - 2 * r), .place = z.place };
    }

    fn setPose(z: *Ziggy, pose: Pose, feeling: Feeling) void {
        for (z.layers) |slot| if (slot) |l| {
            l.svg.setAttribute("class", pose.class());
            const list = l.el.classList();
            defer list.deinit();
            inline for (.{ .happy, .worried, .thinking }) |f| _ = list.toggle("is-" ++ @tagName(f), feeling == f);
        };
    }

    fn walkPose(z: *Ziggy) Pose {
        return if (z.reduced) .none else .walking;
    }

    fn run(z: *Ziggy, steps: []const Step, turn: ?struct { from: f64, to: f64 }) void {
        // An interrupted turn still ends facing the new way.
        if (z.routine) |r| if (r.turn) |t| {
            z.facing = t.to;
            z.dir = t.to;
        };
        var r: Routine = .{ .steps = undefined, .len = steps.len, .start = now() };
        @memcpy(r.steps[0..steps.len], steps);
        if (turn) |t| r.turn = .{ .from = t.from, .to = t.to };
        z.routine = r;
        z.setPose(steps[0].pose, steps[0].feeling);
    }

    fn greet(z: *Ziggy, wave: bool) void {
        if (wave) {
            z.run(&.{ .{ .pose = .looking, .ms = 650 }, .{ .pose = .waving, .ms = 1650 }, .{ .pose = .looking, .ms = 500 }, .{ .pose = .none, .ms = 250 } }, null);
        } else {
            z.run(&.{ .{ .pose = .looking, .ms = 650 }, .{ .pose = .looking, .ms = 1100 }, .{ .pose = .none, .ms = 250 } }, null);
        }
    }

    // Pause, then ease round over 320ms while walking.
    fn turnAround(z: *Ziggy) void {
        z.run(&.{ .{ .pose = .none, .ms = 300 }, .{ .pose = .walking, .ms = 320 } }, .{ .from = z.facing, .to = -z.dir });
    }

    fn advance(z: *Ziggy, t: f64) void {
        const r = if (z.routine) |*r| r else return;
        if (r.turn) |turn| if (r.i == 1) {
            const k = @min(1, (t - r.start) / 320);
            z.facing = turn.from + (turn.to - turn.from) * (0.5 - @cos(std.math.pi * k) / 2);
        };
        if (t - r.start < r.steps[r.i].ms) return;
        r.i += 1;
        r.start = t;
        if (r.i < r.len) return z.setPose(r.steps[r.i].pose, r.steps[r.i].feeling);
        if (r.turn) |turn| {
            z.facing = turn.to;
            z.dir = turn.to;
            z.was_flat = false;
        }
        z.routine = null;
        z.setPose(z.walkPose(), .none);
    }

    fn react(z: *Ziggy, mood: Mood, detail: []const u8) void {
        if (z.layers[0] == null) return;
        var buf: [96]u8 = undefined;
        switch (mood) {
            // Until the build ends.
            .building => {
                z.run(&.{.{ .pose = .looking, .ms = 120_000, .feeling = .thinking }}, null);
                z.say(pick([]const u8, &lines.building), 120_000);
            },
            .success => {
                z.run(&.{ .{ .pose = .looking, .ms = 2400, .feeling = .happy }, .{ .pose = .none, .ms = 250 } }, null);
                z.confetti();
                const fmt = pick([]const u8, &lines.success);
                const text = if (std.mem.indexOf(u8, fmt, "{s}")) |i|
                    std.mem.print(&buf, "{s}{s}{s}", .{ fmt[0..i], detail, fmt[i + 3 ..] }) catch fmt
                else
                    fmt;
                z.say(text, 2800);
            },
            .failure, .crash => {
                z.run(&.{ .{ .pose = .looking, .ms = 3000, .feeling = .worried }, .{ .pose = .none, .ms = 250 } }, null);
                z.say(pick([]const u8, if (mood == .crash) &lines.crash else &lines.failure), 3400);
            },
        }
    }

    fn say(z: *Ziggy, text: []const u8, ms: f64) void {
        const b = z.bubble orelse return;
        b.setTextContent(text);
        const list = b.classList();
        defer list.deinit();
        list.add(.{"is-shown"});
        z.bubble_until = now() + ms;
        z.place_(z.path());
    }

    fn confetti(z: *Ziggy) void {
        if (z.reduced) return;
        const doc = web.document();
        defer doc.deinit();
        for (0..18) |_| {
            const c = doc.createElement("span", null).as(web.HTMLElement);
            defer c.deinit();
            c.setClassName("studio-confetti");
            // Upward, from about Ziggy's middle: it stands upright in both places.
            const angle = -std.math.pi / 2.0 + (random() - 0.5) * std.math.pi * 0.9;
            const dist = 30 + random() * 50;
            var buf: [256]u8 = undefined;
            const css = std.mem.print(&buf, "left:{d:.1}px;top:{d:.1}px;background:{s};--dx:{d:.1}px;--dy:{d:.1}px;--r:{d:.0}deg;animation-delay:{d:.0}ms", .{
                z.at_x, z.at_y - 20, pick([]const u8, &confetti_colors), @cos(angle) * dist, @sin(angle) * dist, (random() - 0.5) * 720, random() * 120,
            }) catch continue;
            const style = c.style();
            defer style.deinit();
            style.setCssText(css);
            c.addEventListener("animationend", .fromFn(removeTarget, .{ .once = true }), null);
            _ = z.box.appendChild(c);
        }
    }

    fn frame(z: *Ziggy, args: []const js.Value) void {
        if (!z.alive) return;
        const t = if (args.len > 0) args[0].float() catch now() else now();
        const dt = @min(0.05, (t - z.last) / 1000);
        z.last = t;
        z.advance(t);
        if (z.bubble) |b| if (z.bubble_until > 0 and t > z.bubble_until) {
            z.bubble_until = 0;
            const list = b.classList();
            defer list.deinit();
            list.remove(.{"is-shown"});
        };
        const p = z.path();
        if (z.s < 0) z.s = p.arc + p.flat * (if (z.reduced) @as(f64, 0.7) else 0.2);
        if (!z.reduced and z.routine == null and p.total() > 0) {
            z.s += @as(f64, if (z.place == .bar) bar_speed else speed) * dt * z.dir;
            const on_flat = p.at(z.s).flat;
            // Stepping onto the flat part: maybe stop somewhere along it.
            if (on_flat and !z.was_flat and random() < stop_chance) {
                const f = 0.25 + random() * 0.5;
                z.stop_at = p.arc + p.flat * (if (z.dir > 0) f else 1 - f);
            }
            z.was_flat = on_flat;
            if (z.stop_at) |stop| if (if (z.dir > 0) z.s >= stop else z.s <= stop) {
                z.s = stop;
                z.stop_at = null;
                z.greet(random() < wave_chance);
            };
            if (z.routine == null and (z.s >= p.total() or z.s <= 0)) {
                z.s = std.math.clamp(z.s, 0, p.total());
                z.turnAround();
            }
        }
        z.place_(p);
        z.raf = web.window().requestAnimationFrame(.bind(z, frame, .{ .once = true }));
    }

    fn place_(z: *Ziggy, p: Path) void {
        const sz = z.size();
        const pt = p.at(std.math.clamp(z.s, 0, p.total()));
        // Sink into the edge along Ziggy's own "down", so the feet tuck behind the frame.
        const sink = if (z.place == .top) sz * hug else 0;
        const rad = pt.a * std.math.pi / 180;
        const x = pt.x - @sin(rad) * sink;
        const y = pt.y + @cos(rad) * sink;
        z.at_x = pt.x;
        z.at_y = pt.y;
        z.placeBubble(pt.x, pt.y, sz, p);
        var buf: [256]u8 = undefined;
        const css = std.mem.print(&buf, "width:{d:.1}px;height:{d:.1}px;transform-origin:{d:.1}px {d:.1}px;transform:translate({d:.1}px,{d:.1}px) rotate({d:.2}deg) scaleX({d:.3})", .{
            sz, sz * aspect, sz * foot_x, sz * aspect * foot_y, x - sz * foot_x, y - sz * aspect * foot_y, pt.a, z.facing,
        }) catch return;
        for (z.layers) |slot| if (slot) |l| {
            const style = l.el.as(web.HTMLElement).style();
            defer style.deinit();
            style.setCssText(css);
        };
    }

    // Inside the frame: under the top edge, or over Ziggy on the floor. On a bar, beside
    // Ziggy, on whichever side has room.
    fn placeBubble(z: *Ziggy, x: f64, y: f64, sz: f64, p: Path) void {
        const b = z.bubble orelse return;
        if (z.bubble_until == 0) return;
        const bw: f64 = @floatFromInt(b.offsetWidth());
        const half = bw / 2;
        const right = x + sz / 2 + 4;
        const left = if (z.place == .bar)
            (if (right + bw <= p.w) right else @max(0, x - sz / 2 - 4 - bw))
        else
            std.math.clamp(x, half + 4, @max(half + 4, p.w - half - 4));
        const top = switch (z.place) {
            .top => y + 10,
            .bottom => y - sz * aspect - 8,
            .bar => p.h / 2,
        };
        var buf: [96]u8 = undefined;
        const style = b.style();
        defer style.deinit();
        style.setCssText(std.mem.print(&buf, "left:{d:.1}px;top:{d:.1}px", .{ left, top }) catch return);
    }
};

fn onClick(z: *Ziggy, args: []const js.Value) void {
    // Not a click on what Ziggy stands on (the bar opens and closes the panel).
    if (args.len > 0) {
        const ev: web.Event = .{ .h = args[0] };
        ev.stopPropagation();
    }
    z.greet(true);
}

fn removeTarget(args: []const js.Value) void {
    if (args.len == 0) return;
    const ev: web.Event = .{ .h = args[0] };
    const t = ev.target() orelse return;
    defer t.deinit();
    t.as(web.Element).remove();
}

/// The camera frame's corner radius in px (a percentage is of `w`).
pub fn frameRadius(box: web.HTMLElement, w: f64) f64 {
    const frame = box.querySelector(".studio-camera-frame") orelse return 0;
    defer frame.deinit();
    const cs = web.window().getComputedStyle(frame, null);
    defer cs.deinit();
    const raw = cs.getPropertyValue(gpa, "border-top-left-radius") catch return 0;
    defer gpa.free(raw);
    if (std.mem.endsWith(u8, raw, "%")) return (std.fmt.parseFloat(f64, raw[0 .. raw.len - 1]) catch 0) / 100 * w;
    return std.fmt.parseFloat(f64, std.mem.trimEnd(u8, raw, "px")) catch 0;
}

const Slot = struct { z: Ziggy = undefined, on: bool = false };
var slots: std.EnumArray(Which, Slot) = .initFill(.{});

/// Shows Ziggy on `box` (the handle is kept), or moves it to another `place`.
pub fn show(which: Which, box: web.HTMLElement, place: Place) void {
    const slot = slots.getPtr(which);
    if (slot.on) {
        // A box taken out of the page was replaced: start again on the new one.
        if (!slot.z.box.isConnected()) {
            hide(which);
        } else {
            box.deinit();
            if (slot.z.place == place) return;
            slot.z.place = place;
            slot.z.s = -1;
            slot.z.build();
            return;
        }
    }
    const mq = web.window().matchMedia("(prefers-reduced-motion: reduce)");
    defer mq.deinit();
    slot.* = .{ .z = .{ .box = box, .place = place, .alive = true, .reduced = mq.matches(), .last = now() }, .on = true };
    if (svg_text != null) return start(&slot.z);
    if (svg_loading) return;
    svg_loading = true;
    const p = web.window().fetch(src, null);
    defer p.deinit();
    p.then(.fromFn(onResponse, .{ .once = true }), null);
}

pub fn hide(which: Which) void {
    const slot = slots.getPtr(which);
    if (!slot.on) return;
    slot.on = false;
    slot.z.destroy();
}

pub fn shown(which: Which) bool {
    return slots.getPtr(which).on;
}

pub fn react(which: Which, mood: Mood, detail: []const u8) void {
    const slot = slots.getPtr(which);
    if (slot.on) slot.z.react(mood, detail);
}

fn start(z: *Ziggy) void {
    z.build();
    z.raf = web.window().requestAnimationFrame(.bind(z, Ziggy.frame, .{ .once = true }));
}

fn onResponse(args: []const js.Value) void {
    if (args.len == 0) return;
    const res: web.Response = .{ .h = args[0] };
    if (!res.ok()) {
        svg_loading = false;
        return;
    }
    const p = res.text();
    defer p.deinit();
    p.then(.fromFn(onText, .{ .once = true }), null);
}

fn onText(args: []const js.Value) void {
    svg_loading = false;
    if (args.len == 0) return;
    svg_text = args[0].string(gpa) catch return;
    for (&slots.values) |*slot| if (slot.on) start(&slot.z);
}
