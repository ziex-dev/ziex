// The studio's compositor: captures this tab, crops it to a target, follows typing and
// clicks (auto zoom), draws the pointer with a ripple on each click, floats the camera to a corner while zoomed and brings it forward
// while you only talk. Its canvas feeds a recording (downloaded) and a presenter window (for a
// meeting to share). The canvas does the pixels; this decides where they go, each frame.
const std = @import("std");
const zx = @import("zx");
const camera = @import("camera.zig");
const ziggy = @import("ziggy.zig");

const web = zx.client.web;
const js = zx.client.js;
const gpa = zx.allocator;
const Rect = camera.Rect;

pub const Smoothness = enum { snappy, smooth, cinematic };
pub const Follow = enum { close, balanced, loose };
pub const Float = enum { off, zoomed, always };
pub const Corner = enum { br, bl, tr, tl };
/// `same` keeps the shape the camera has on the page.
pub const FloatShape = enum { same, square, rounded, round, circle };
/// The talking view: full bleed, or inset with rounded corners.
pub const TalkShape = enum { square, rounded, round };

pub const Options = struct {
    /// What to show; null for the whole viewport. The compositor keeps its own handle.
    target: ?web.Element = null,
    /// Output size; 0 uses the target's captured size.
    width: u32 = 0,
    height: u32 = 0,
    /// Above 1 zooms in on typing and clicks.
    zoom: f64 = 1,
    smooth: Smoothness = .smooth,
    follow: Follow = .balanced,
    /// After this long without input the camera fills the frame; 0 never.
    talk_after_ms: f64 = 0,
    /// Only input inside elements matching this zooms, if given.
    zoom_within: ?[]const u8 = null,
    camera_float: Float = .off,
    float_corner: Corner = .br,
    /// The floating camera's height, as a share of the output's.
    float_size: f64 = 0.3,
    float_shape: FloatShape = .same,
    talk_shape: TalkShape = .square,
    bitrate: u32 = 12_000_000,
};

pub const Status = enum { record_start, record_stop, present_start, present_stop, present_blocked, failed };

/// Told when recording or presenter output starts or stops.
pub var on_status: ?*const fn (Status) void = null;

fn emit(s: Status) void {
    if (on_status) |f| f(s);
}

const fps = 30.0;
// How long after the last key or click the view stays zoomed.
const zoom_hold_ms = 3000.0;

const Feel = struct { spring: f64, deadzone: f64 };

// `spring` is how stiffly the view follows (a critically damped spring, so it never
// overshoots); `deadzone` is how far, as a share of the view's half size, the focus may
// wander from the centre before the view moves.
fn feelOf(s: Smoothness, f: Follow) Feel {
    return .{
        .spring = switch (s) {
            .snappy => 9,
            .smooth => 5,
            .cinematic => 2.8,
        },
        .deadzone = switch (f) {
            .close => 0.4,
            .balanced => 0.65,
            .loose => 0.85,
        },
    };
}

const mime_types = [_][]const u8{
    "video/mp4;codecs=avc1.640028,mp4a.40.2",
    "video/mp4",
    "video/webm;codecs=vp9,opus",
    "video/webm;codecs=vp8,opus",
    "video/webm",
};

fn now() f64 {
    const perf = web.window().performance();
    defer perf.deinit();
    return perf.now();
}

// --- Motion ---

// A critically damped spring: eases in and out, never overshoots. Stepped in small
// semi-implicit Euler steps, so it stays stable at any frame gap.
const Spring = struct {
    pos: f64 = 0,
    vel: f64 = 0,
    goal: f64 = 0,
    stiffness: f64,

    fn step(s: *Spring, dt_: f64) void {
        var dt = dt_;
        while (dt > 0) {
            const h = @min(dt, 1.0 / 120.0);
            const w = s.stiffness;
            s.vel += (w * w * (s.goal - s.pos) - 2 * w * s.vel) * h;
            s.pos += s.vel * h;
            dt -= h;
        }
    }

    fn at(stiffness: f64, v: f64) Spring {
        return .{ .pos = v, .goal = v, .stiffness = stiffness };
    }
};

fn clamp(v: f64, lo: f64, hi: f64) f64 {
    return @min(@max(v, lo), @max(lo, hi));
}

fn lerp(a: f64, b: f64, k: f64) f64 {
    return a + (b - a) * k;
}

const Point = struct { x: f64, y: f64 };

// --- Input: keys, clicks and movement, here and in same-origin frames ---

const Input = struct {
    /// Any input at all, for the talking view.
    last_any: f64 = 0,
    /// Typing or clicking where zoom applies; 0 asks to zoom out.
    last_zoom: f64 = 0,
    focus: ?Point = null,
    caret: bool = false,
    within: ?[]const u8 = null,
    last_move: Point = .{ .x = -1e9, .y = -1e9 },
    /// The pointer, in this page's viewport, for the drawn cursor.
    pointer: ?Point = null,
    last_move_t: f64 = 0,
    last_key_t: f64 = 0,
    ripples: [8]Ripple = @splat(.{}),
    next_ripple: usize = 0,
};

const Ripple = struct { x: f64 = 0, y: f64 = 0, t: f64 = -1e9 };

var input: Input = .{};

// Where events come from: this page, or a frame in it (its element, for offsets).
const Source = struct { frame: ?web.Element };
var main_source: Source = .{ .frame = null };
var main_attached = false;

fn attach(target: web.EventTarget, src: *Source) void {
    target.addEventListener("keydown", .bind(src, onKey, .{}), .{ .capture = true });
    target.addEventListener("pointerdown", .bind(src, onPointerDown, .{}), .{ .capture = true });
    target.addEventListener("pointermove", .bind(src, onPointerMove, .{}), .{ .capture = true, .passive = true });
    target.addEventListener("wheel", .bind(src, onWheel, .{}), .{ .capture = true, .passive = true });
}

// This page once; each same-origin frame's document as it loads.
fn watchInput() void {
    const win = web.window();
    defer win.deinit();
    if (!main_attached) {
        main_attached = true;
        attach(win.as(web.EventTarget), &main_source);
    }
    const doc = web.document();
    defer doc.deinit();
    const frames = doc.querySelectorAll("iframe");
    defer frames.deinit();
    for (0..frames.length()) |i| {
        const node = frames.item(@intCast(i)) orelse continue;
        const f = node.as(web.Element);
        if (f.hasAttribute("data-studio-watch")) {
            f.deinit();
            continue;
        }
        f.setAttribute("data-studio-watch", "");
        const src = gpa.create(Source) catch continue;
        src.* = .{ .frame = f };
        f.addEventListener("load", .bind(src, onFrameLoad, .{}), null);
        attachFrame(src);
    }
}

fn onFrameLoad(src: *Source, _: []const js.Value) void {
    attachFrame(src);
}

fn attachFrame(src: *Source) void {
    const f = src.frame orelse return;
    // Another origin's frame has no document here; its input stays its own.
    const fdoc = f.as(web.HTMLIFrameElement).contentDocument() orelse return;
    fdoc.deinit();
    // A frame not yet given a window has nothing to listen on.
    const w = f.as(web.HTMLIFrameElement).contentWindow();
    if (w.typeOf() != .object) return w.deinit();
    // Marked on the window, not the document: a window kept from the frame's first blank
    // page keeps its listeners, and mustn't get a second set.
    const obj: js.Object = .{ .value = w };
    defer obj.deinit();
    if (obj.get(?bool, "__studioInput") catch null) |_| return;
    obj.set("__studioInput", true) catch return;
    attach(.{ .h = w }, src);
}

fn zooms(target: ?web.EventTarget, src: *Source) bool {
    const within = input.within orelse return true;
    if (src.frame) |f| {
        const hit = f.closest(within) orelse return false;
        hit.deinit();
        return true;
    }
    const t = target orelse return false;
    const hit = t.as(web.Element).closest(within) orelse return false;
    hit.deinit();
    return true;
}

fn offsetOf(src: *Source) Point {
    const f = src.frame orelse return .{ .x = 0, .y = 0 };
    const r = camera.rectOf(f);
    return .{ .x = r.left, .y = r.top };
}

fn onKey(src: *Source, args: []const js.Value) void {
    if (cap == null or args.len == 0) return;
    const ev: web.KeyboardEvent = .{ .h = args[0] };
    input.last_any = now();
    input.last_key_t = input.last_any;
    const target = ev.target();
    defer if (target) |t| t.deinit();
    if (!zooms(target, src)) return;
    const key = ev.key(gpa) catch return;
    defer gpa.free(key);
    if ((ev.metaKey() or ev.ctrlKey()) and std.mem.eql(u8, key, "Enter")) {
        input.last_zoom = 0;
        return;
    }
    for ([_][]const u8{ "Shift", "Meta", "Control", "Alt" }) |m| if (std.mem.eql(u8, key, m)) return;
    input.last_zoom = now();
    input.caret = true;
}

fn onPointerDown(src: *Source, args: []const js.Value) void {
    if (cap == null or args.len == 0) return;
    const ev: web.PointerEvent = .{ .h = args[0] };
    input.last_any = now();
    const o = offsetOf(src);
    const at: Point = .{ .x = @as(f64, @floatFromInt(ev.clientX())) + o.x, .y = @as(f64, @floatFromInt(ev.clientY())) + o.y };
    // Every click ripples, zoom or not.
    input.pointer = at;
    input.last_move = at;
    input.last_move_t = input.last_any;
    input.ripples[input.next_ripple] = .{ .x = at.x, .y = at.y, .t = input.last_any };
    input.next_ripple = (input.next_ripple + 1) % input.ripples.len;
    const target = ev.target();
    defer if (target) |t| t.deinit();
    if (!zooms(target, src)) return;
    const el = if (target) |t| t.as(web.Element) else return;
    if (el.closest("#pg-run-btn, .pg-browser-run, .pg-http-send")) |run| {
        run.deinit();
        input.last_zoom = 0;
        return;
    }
    input.focus = at;
    input.last_zoom = now();
    input.caret = if (el.closest(".cm-editor")) |ed| blk: {
        ed.deinit();
        break :blk true;
    } else false;
}

// Moving the pointer is input too, but doesn't zoom.
fn onPointerMove(src: *Source, args: []const js.Value) void {
    if (cap == null or args.len == 0) return;
    const ev: web.PointerEvent = .{ .h = args[0] };
    const o = offsetOf(src);
    const p: Point = .{ .x = @as(f64, @floatFromInt(ev.clientX())) + o.x, .y = @as(f64, @floatFromInt(ev.clientY())) + o.y };
    input.pointer = p;
    if (@abs(p.x - input.last_move.x) + @abs(p.y - input.last_move.y) < 4) return;
    input.last_move = p;
    input.last_any = now();
    input.last_move_t = input.last_any;
}

fn onWheel(_: *Source, _: []const js.Value) void {
    if (cap != null) input.last_any = now();
}

/// The editor's caret, in this page's viewport, if one has focus (here or in a frame).
fn caretPoint() ?Point {
    const doc = web.document();
    defer doc.deinit();
    const active = doc.activeElement() orelse return null;
    defer active.deinit();
    var o: Point = .{ .x = 0, .y = 0 };
    var fdoc: ?web.Document = null;
    defer if (fdoc) |d| d.deinit();
    const tag = active.tagName(gpa) catch return null;
    defer gpa.free(tag);
    if (std.mem.eql(u8, tag, "IFRAME")) {
        fdoc = active.as(web.HTMLIFrameElement).contentDocument() orelse return null;
        const r = camera.rectOf(active);
        o = .{ .x = r.left, .y = r.top };
    }
    const inner = if (fdoc) |d| d.activeElement() orelse return null else active.as(web.Element);
    defer if (fdoc != null) inner.deinit();
    const editor = inner.closest(".cm-editor") orelse return null;
    defer editor.deinit();
    const cursor = editor.querySelector(".cm-cursor-primary, .cm-cursor") orelse return null;
    defer cursor.deinit();
    const r = camera.rectOf(cursor);
    if (r.height <= 0) return null;
    return .{ .x = r.left + o.x, .y = r.top + r.height / 2 + o.y };
}

// --- Auto zoom: follows the caret while typing and the pointer on clicks; Run zooms out ---

const AutoZoom = struct {
    x: Spring,
    y: Spring,
    z: Spring,
    zoom: f64,
    feel: Feel,
    focus: Point,
    was_on: bool = false,

    fn init(area: Rect, zoom: f64, feel: Feel) AutoZoom {
        const cx = area.left + area.width / 2;
        const cy = area.top + area.height / 2;
        return .{ .x = .at(feel.spring, cx), .y = .at(feel.spring, cy), .z = .at(feel.spring, 1), .zoom = zoom, .feel = feel, .focus = .{ .x = cx, .y = cy } };
    }

    /// How far zoomed in, 0 (not at all) to 1 (fully).
    fn amount(a: *const AutoZoom) f64 {
        return std.math.clamp((a.z.pos - 1) / (a.zoom - 1), 0, 1);
    }

    fn view(a: *AutoZoom, dt: f64, r: Rect) Rect {
        const t = now();
        const on = input.last_zoom > 0 and t - input.last_zoom < zoom_hold_ms;
        if (input.focus) |f| a.focus = f;
        if (on and input.caret) if (caretPoint()) |c| {
            a.focus = c;
        };

        a.z.goal = if (on) a.zoom else 1;
        const half_w = r.width / a.z.goal / 2;
        const half_h = r.height / a.z.goal / 2;
        if (!on) {
            a.x.goal = r.left + r.width / 2;
            a.y.goal = r.top + r.height / 2;
        } else if (!a.was_on) {
            a.x.goal = a.focus.x;
            a.y.goal = a.focus.y;
        } else {
            // Re-centre only when the focus leaves the middle of the shot, and only along the
            // way it left: typing along a line pans sideways without bobbing up and down.
            if (@abs(a.focus.x - a.x.goal) > half_w * a.feel.deadzone) a.x.goal = a.focus.x;
            if (@abs(a.focus.y - a.y.goal) > half_h * a.feel.deadzone) a.y.goal = a.focus.y;
        }
        a.was_on = on;
        // Clamped before easing, so the view never chases a point it can't reach.
        a.x.goal = clamp(a.x.goal, r.left + half_w, r.left + r.width - half_w);
        a.y.goal = clamp(a.y.goal, r.top + half_h, r.top + r.height - half_h);
        a.x.step(dt);
        a.y.step(dt);
        a.z.step(dt);

        const z = @max(1, a.z.pos);
        const w = r.width / z;
        const h = r.height / z;
        const cx = clamp(a.x.pos, r.left + w / 2, r.left + r.width - w / 2);
        const cy = clamp(a.y.pos, r.top + h / 2, r.top + r.height - h / 2);
        return .{ .left = cx - w / 2, .top = cy - h / 2, .width = w, .height = h };
    }
};

// --- Capture ---

const Capture = struct {
    display: web.MediaStream,
    video: web.HTMLVideoElement,
    canvas: web.HTMLCanvasElement,
    ctx: web.CanvasRenderingContext2D,
    track: web.MediaStreamTrack,
    opts: Options,
    zoom: ?AutoZoom,
    talk: Spring = .{ .stiffness = 7 },
    /// The drawn cursor: where it is, and how visible.
    cursor_x: Spring = .{ .stiffness = 28 },
    cursor_y: Spring = .{ .stiffness = 28 },
    cursor_a: Spring = .{ .stiffness = 12 },
    cursor_placed: bool = false,
    raf: u32 = 0,
    last_draw: f64 = 0,
    frames: u32 = 0,
    /// Set when a presenter window was blocked: the capture waits a while for a second click.
    idle_until: f64 = 0,
};

var cap: ?Capture = null;
var capturing = false;
var pending_opts: Options = .{};
var want_record = false;
var want_mic = false;
var want_present = false;

fn areaOf(opts: Options) Rect {
    if (opts.target) |t| return camera.rectOf(t);
    const win = web.window();
    defer win.deinit();
    return .{ .left = 0, .top = 0, .width = @floatFromInt(win.innerWidth()), .height = @floatFromInt(win.innerHeight()) };
}

fn ensure(opts: Options) void {
    if (cap != null) return proceed();
    if (capturing) return;
    capturing = true;
    pending_opts = opts;
    if (opts.target) |t| pending_opts.target = .{ .h = t.h.dup() };
    const win = web.window();
    defer win.deinit();
    const dpr = win.devicePixelRatio();
    const nav = win.navigator();
    defer nav.deinit();
    const devices = nav.mediaDevices();
    defer devices.deinit();
    const iw: f64 = @floatFromInt(win.innerWidth());
    const ih: f64 = @floatFromInt(win.innerHeight());
    // The tab at its full device resolution, so zooming in stays sharp. No "Share this tab
    // instead" bar on other tabs, the presenter window among them. No cursor: one is drawn.
    const p = devices.object().call(js.Value, "getDisplayMedia", .{.{
        .video = .{ .displaySurface = "browser", .frameRate = .{ .ideal = 60 }, .width = .{ .ideal = iw * dpr, .max = 4096 }, .height = .{ .ideal = ih * dpr, .max = 4096 }, .cursor = "never" },
        .audio = false,
        .preferCurrentTab = true,
        .selfBrowserSurface = "include",
        .surfaceSwitching = "exclude",
    }}) catch return captureFailed(false);
    const promise: web.Promise = .{ .h = p };
    defer promise.deinit();
    promise.then(.fromFn(onCaptured, .{ .once = true }), .fromFn(onCaptureError, .{ .once = true }));
}

fn onCaptureError(args: []const js.Value) void {
    // Canceling the picker isn't an error.
    var canceled = false;
    if (args.len > 0) {
        const err: js.Object = .{ .value = args[0] };
        const name = err.getAlloc(js.String, gpa, "name") catch "";
        defer if (name.len > 0) gpa.free(name);
        canceled = std.mem.eql(u8, name, "NotAllowedError");
    }
    captureFailed(!canceled);
}

fn captureFailed(failed: bool) void {
    capturing = false;
    if (pending_opts.target) |t| t.deinit();
    pending_opts = .{};
    if (failed) emit(.failed);
    if (want_record) emit(.record_stop);
    if (want_present) emit(.present_stop);
    want_record = false;
    want_present = false;
}

fn onCaptured(args: []const js.Value) void {
    capturing = false;
    if (args.len == 0) return captureFailed(true);
    const display: web.MediaStream = .{ .h = args[0].dup() };
    const opts = pending_opts;
    pending_opts = .{};

    const doc = web.document();
    defer doc.deinit();
    const video = doc.createElement("video", null).as(web.HTMLVideoElement);
    video.setMuted(true);
    video.setPlaysInline(true);
    video.setSrcObject(display);
    // In the page, but unseen: a detached video may not decode frames.
    const vstyle = video.style();
    vstyle.setCssText("position:fixed;left:0;top:0;width:2px;height:2px;opacity:0;pointer-events:none");
    vstyle.deinit();
    if (doc.body()) |body| {
        defer body.deinit();
        _ = body.appendChild(video);
    }
    video.play().deinit();

    const win = web.window();
    defer win.deinit();
    const area = areaOf(opts);
    const dpr = win.devicePixelRatio();
    const canvas = doc.createElement("canvas", null).as(web.HTMLCanvasElement);
    canvas.setWidth(even(if (opts.width > 0) @floatFromInt(opts.width) else area.width * dpr));
    canvas.setHeight(even(if (opts.height > 0) @floatFromInt(opts.height) else area.height * dpr));
    const ctx: web.CanvasRenderingContext2D = .{ .h = canvas.getContext("2d", null) };
    ctx.setImageSmoothingQuality(.high);

    const cstream: js.Object = .{ .value = canvas.object().call(js.Value, "captureStream", .{fps}) catch return captureFailed(true) };
    defer cstream.deinit();
    const vtracks: js.Object = .{ .value = cstream.call(js.Value, "getVideoTracks", .{}) catch return captureFailed(true) };
    defer vtracks.deinit();
    const track: web.MediaStreamTrack = .{ .h = vtracks.value.at(0) };

    // The browser's own "Stop sharing" ends everything.
    const dtracks: js.Object = .{ .value = display.getVideoTracks() };
    defer dtracks.deinit();
    const dtrack: web.MediaStreamTrack = .{ .h = dtracks.value.at(0) };
    defer dtrack.deinit();
    dtrack.addEventListener("ended", .fromFn(onDisplayEnded, .{ .once = true }), null);

    input = .{ .within = opts.zoom_within, .last_any = now() };
    screen_latency = 0;
    cam_latency = 0;
    cam_watching = false;
    watchFrames(video, onScreenFrame);
    cap = .{
        .display = display,
        .video = video,
        .canvas = canvas,
        .ctx = ctx,
        .track = track,
        .opts = opts,
        .zoom = if (opts.zoom > 1) AutoZoom.init(area, opts.zoom, feelOf(opts.smooth, opts.follow)) else null,
        .last_draw = now(),
    };
    cap.?.raf = win.requestAnimationFrame(.fromFn(frame, .{ .once = true }));
    proceed();
    watchInput();
}

fn even(n: f64) u32 {
    return @max(2, @as(u32, @intFromFloat(@round(n / 2))) * 2);
}

fn proceed() void {
    if (want_record) {
        want_record = false;
        beginRecording();
    }
    if (want_present) {
        want_present = false;
        openPresenter();
    }
}

fn onDisplayEnded(_: []const js.Value) void {
    stopRecording();
    stopPresenting();
    teardown();
}

fn teardownIfIdle() void {
    if (rec == null and presenter == null) teardown();
}

fn teardown() void {
    const c = cap orelse return;
    cap = null;
    const win = web.window();
    defer win.deinit();
    win.cancelAnimationFrame(c.raf);
    c.track.stop();
    c.track.deinit();
    stopTracks(c.display);
    c.display.deinit();
    c.video.setSrcObject(null);
    c.video.remove();
    c.video.deinit();
    c.ctx.deinit();
    c.canvas.deinit();
    if (c.opts.target) |t| t.deinit();
}

fn stopTracks(s: web.MediaStream) void {
    const tracks: js.Object = .{ .value = s.getTracks() };
    defer tracks.deinit();
    const n = tracks.get(u32, "length") catch 0;
    for (0..n) |i| {
        const t: web.MediaStreamTrack = .{ .h = tracks.value.at(i) };
        defer t.deinit();
        t.stop();
    }
}

// --- Drawing ---

fn frame(args: []const js.Value) void {
    const c = if (cap) |*c| c else return;
    const win = web.window();
    defer win.deinit();
    c.raf = win.requestAnimationFrame(.fromFn(frame, .{ .once = true }));
    const t = if (args.len > 0) args[0].float() catch now() else now();
    // At the output's rate: the display may refresh faster. Presenting draws every
    // frame up to 60fps, so the shared window lags the voice as little as it can.
    const rate: f64 = if (presenter != null) 60 else fps;
    if (t - c.last_draw < 1000.0 / rate - 4) return;
    const dt = @min(0.1, (t - c.last_draw) / 1000);
    c.last_draw = t;
    c.frames +%= 1;
    if (c.idle_until > 0 and t > c.idle_until) {
        c.idle_until = 0;
        return teardownIfIdle();
    }
    // A presenter window closed by the user.
    if (c.frames % 15 == 0) if (presenter) |l| if (l.closed()) {
        stopPresenting();
        if (cap == null) return;
    };
    // The preview's frame is made anew on each run: listen to new ones as they come.
    if (c.frames % 15 == 0) watchInput();
    if (!cam_watching) if (camera.feed()) |f| {
        cam_watching = true;
        watchFrames(f.video, onCamFrame);
    };
    draw(&cap.?, dt, t);
    if (presenter_ctx) |p| p.drawImage(cap.?.canvas, 0, 0);
}

fn draw(c: *Capture, dt: f64, t: f64) void {
    const ctx = c.ctx;
    const win = web.window();
    defer win.deinit();
    const area = areaOf(c.opts);
    const view = if (c.zoom) |*z| z.view(dt, area) else area;
    const W: f64 = @floatFromInt(c.canvas.width());
    const H: f64 = @floatFromInt(c.canvas.height());
    const vw: f64 = @floatFromInt(c.video.videoWidth());
    const scale = vw / @as(f64, @floatFromInt(@max(1, win.innerWidth())));

    ctx.setFillStyle("#000");
    ctx.fillRect(0, 0, W, H);
    // Fit, so a view that changed shape isn't stretched.
    const s = @min(W / view.width, H / view.height);
    const w = view.width * s;
    const h = view.height * s;
    const ox = (W - w) / 2;
    const oy = (H - h) / 2;
    if (vw > 0 and view.width > 0 and view.height > 0) {
        // Bars, when the view's shape isn't the output's: the same view, filling and blurred.
        if (W - w > 1 or H - h > 1) drawBackdrop(ctx, c.video, view, scale, W, H);
        ctx.drawImage9(c.video, view.left * scale, view.top * scale, view.width * scale, view.height * scale, ox, oy, w, h);
    }
    drawPointer(c, dt, t, view, s, ox, oy, @min(W / area.width, H / area.height));

    const feed = camera.feed() orelse {
        c.talk.goal = 0;
        c.talk.step(dt);
        return;
    };
    const toOut = struct {
        fn f(r: Rect, v: Rect, ss: f64, x0: f64, y0: f64) Bubble {
            return .{ .x = x0 + (r.left - v.left) * ss, .y = y0 + (r.top - v.top) * ss, .w = r.width * ss, .h = r.height * ss, .r = 0 };
        }
    }.f;

    // The floating camera: in step with the zoom, it moves from its place on the page to a
    // corner, drawn from the camera itself; its place on the page is blanked meanwhile, so
    // a cut-off copy never shows.
    const zf: f64 = switch (c.opts.camera_float) {
        .off => 0,
        .always => 1,
        .zoomed => if (c.zoom) |*z| z.amount() else 0,
    };
    // Eased out, so it leaves as the zoom starts rather than once the zoom is well along.
    const f = 1 - (1 - zf) * (1 - zf);
    var here = toOut(feed.rect, view, s, ox, oy);
    here.r = feed.radius * s;
    var cam = here;
    if (f > 0.002) {
        // On its way, the camera is drawn from where it sits unzoomed: always whole in the
        // frame, where the zoomed page soon pushes its place over the edge.
        const s0 = @min(W / area.width, H / area.height);
        var home = toOut(feed.rect, area, s0, (W - area.width * s0) / 2, (H - area.height * s0) / 2);
        home.r = feed.radius * s0;
        const a = toOut(feed.area, view, s, ox, oy);
        ctx.save();
        // The whole host goes at once: Ziggy rides the camera instead (below), and is
        // back on the page right where that one stands when the camera is home.
        ctx.setFillStyle(feed.background);
        ctx.beginPath();
        ctx.roundRect(here.x - 1, here.y - 1, here.w + 2, here.h + 2, here.r + 1);
        ctx.fill(null);
        ctx.fillRect(a.x, a.y, a.w, a.h);
        ctx.restore();
        here = home;

        const fh = c.opts.float_size * H;
        const fcircle = switch (c.opts.float_shape) {
            .same => feed.circle,
            .circle => true,
            else => false,
        };
        // A round camera on the page has no width of its own to keep.
        const aspect = if (feed.circle) 4.0 / 3.0 else std.math.clamp(feed.rect.width / feed.rect.height, 1, 16.0 / 9.0);
        const fw = if (fcircle) fh else fh * aspect;
        const m = 0.03 * H;
        const left = c.opts.float_corner == .bl or c.opts.float_corner == .tl;
        const top = c.opts.float_corner == .tr or c.opts.float_corner == .tl;
        const fx = if (left) m else W - fw - m;
        const fy = if (top) m else H - fh - m;
        const fr = if (fcircle) fw / 2 else switch (c.opts.float_shape) {
            .same => feed.radius / feed.rect.height * fh,
            .square => 0,
            .rounded => 0.07 * fh,
            .round => 0.16 * fh,
            .circle => unreachable,
        };
        cam = .{ .x = lerp(here.x, fx, f), .y = lerp(here.y, fy, f), .w = lerp(here.w, fw, f), .h = lerp(here.h, fh, f), .r = lerp(here.r, fr, f) };
        // The same Ziggy, riding the camera.
        const zframe: ziggy.Frame = .{ .x = cam.x, .y = cam.y, .w = cam.w, .h = cam.h, .r = cam.r };
        ziggy.drawOnCamera(ctx, zframe, .behind);
        drawCamera(ctx, feed.video, cam, f);
        ziggy.drawOnCamera(ctx, zframe, .over);
    }

    // The talking view: the camera grows from where it is to fill the frame.
    const talking = c.opts.talk_after_ms > 0 and t - input.last_any > c.opts.talk_after_ms;
    c.talk.goal = if (talking) 1 else 0;
    // Back quickly when you start working again.
    c.talk.stiffness = if (talking) 4 else 10;
    c.talk.step(dt);
    const k = std.math.clamp(c.talk.pos, 0, 1);
    if (k > 0.002) {
        ctx.save();
        var buf: [32]u8 = undefined;
        const blur = 0.02 * H * k;
        if (blur >= 0.5 and vw > 0 and view.width > 0 and view.height > 0) {
            var fbuf: [32]u8 = undefined;
            ctx.setFilter(std.mem.print(&fbuf, "blur({d:.1}px)", .{blur}) catch "none");
            const pad = 2 * blur;
            ctx.drawImage9(c.video, view.left * scale, view.top * scale, view.width * scale, view.height * scale, ox - pad, oy - pad, w + 2 * pad, h + 2 * pad);
            ctx.setFilter("none");
        }
        ctx.setFillStyle(std.mem.print(&buf, "rgba(0,0,0,{d:.3})", .{0.45 * k}) catch "#000");
        ctx.fillRect(0, 0, W, H);
        ctx.restore();
        const inset: f64 = if (c.opts.talk_shape == .square) 0 else 0.025 * H;
        const goal_r: f64 = switch (c.opts.talk_shape) {
            .square => 0,
            .rounded => 0.03 * H,
            .round => 0.08 * H,
        };
        // The corners change only at the end of the way, so the camera keeps its shape
        // while it grows, and gets it back first when it shrinks.
        const rk = smoothstep(0.85, 1, k);
        drawCamera(ctx, feed.video, .{
            .x = lerp(cam.x, inset, k),
            .y = lerp(cam.y, inset, k),
            .w = lerp(cam.w, W - 2 * inset, k),
            .h = lerp(cam.h, H - 2 * inset, k),
            .r = lerp(cam.r, goal_r, rk),
        }, 1 - k);
    }
}

fn drawBackdrop(ctx: web.CanvasRenderingContext2D, v: web.HTMLVideoElement, view: Rect, scale: f64, W: f64, H: f64) void {
    const cs = @max(W / view.width, H / view.height);
    const cw = view.width * cs;
    const ch = view.height * cs;
    const blur = 0.03 * H;
    var buf: [32]u8 = undefined;
    ctx.save();
    ctx.setFilter(std.mem.print(&buf, "blur({d:.1}px) brightness(0.6)", .{blur}) catch "none");
    ctx.drawImage9(v, view.left * scale, view.top * scale, view.width * scale, view.height * scale, (W - cw) / 2 - 2 * blur, (H - ch) / 2 - 2 * blur, cw + 4 * blur, ch + 4 * blur);
    ctx.restore();
}

// How long a click's ripple lasts, and how long the cursor stays after the pointer stops.
const ripple_ms = 550.0;
const cursor_idle_ms = 2500.0;

// The pointer, drawn: the capture has none. Eased, so it glides; hidden while typing or
// left alone. Each click leaves a ripple.
fn drawPointer(c: *Capture, dt: f64, t: f64, view: Rect, s: f64, ox: f64, oy: f64, s0: f64) void {
    const ctx = c.ctx;
    // Grows with the zoom, but not as much, so it doesn't loom.
    const zs = s0 * @sqrt(@max(1, s / s0));

    for (input.ripples) |r| {
        const age = (t - r.t) / ripple_ms;
        if (age < 0 or age >= 1) continue;
        const e = 1 - (1 - age) * (1 - age);
        const x = ox + (r.x - view.left) * s;
        const y = oy + (r.y - view.top) * s;
        var buf: [48]u8 = undefined;
        ctx.save();
        ctx.beginPath();
        ctx.arc(x, y, (6 + 22 * e) * zs, 0, 2 * std.math.pi, null);
        ctx.setFillStyle(std.mem.print(&buf, "rgba(74,222,128,{d:.3})", .{0.28 * (1 - age)}) catch "rgba(74,222,128,0.2)");
        ctx.fill(null);
        ctx.setStrokeStyle(std.mem.print(&buf, "rgba(255,255,255,{d:.3})", .{0.85 * (1 - age)}) catch "#fff");
        ctx.setLineWidth(2 * zs);
        ctx.stroke();
        ctx.restore();
    }

    const p = input.pointer orelse return;
    const visible = input.last_move_t > input.last_key_t and t - input.last_move_t < cursor_idle_ms;
    c.cursor_a.goal = if (visible) 1 else 0;
    c.cursor_a.step(dt);
    if (!c.cursor_placed) {
        c.cursor_x = .at(c.cursor_x.stiffness, p.x);
        c.cursor_y = .at(c.cursor_y.stiffness, p.y);
        c.cursor_placed = true;
    }
    c.cursor_x.goal = p.x;
    c.cursor_y.goal = p.y;
    c.cursor_x.step(dt);
    c.cursor_y.step(dt);
    // Out of sight, it waits where the pointer is instead of gliding in from where it was.
    if (c.cursor_a.pos < 0.02) {
        c.cursor_x = .at(c.cursor_x.stiffness, p.x);
        c.cursor_y = .at(c.cursor_y.stiffness, p.y);
    }
    const a = std.math.clamp(c.cursor_a.pos, 0, 1);
    if (a < 0.02) return;

    // An arrow 20px tall, its tip at the pointer.
    const k = zs * 20.0 / 19.0;
    const x0 = ox + (c.cursor_x.pos - view.left) * s;
    const y0 = oy + (c.cursor_y.pos - view.top) * s;
    const pts = [_][2]f64{ .{ 0, 0 }, .{ 0, 16 }, .{ 4, 12.5 }, .{ 7, 19 }, .{ 9.5, 18 }, .{ 6.5, 11.5 }, .{ 12, 11.5 } };
    ctx.save();
    ctx.setGlobalAlpha(a);
    ctx.setShadowColor("rgba(0,0,0,0.35)");
    ctx.setShadowBlur(4 * zs);
    ctx.setShadowOffsetY(1.5 * zs);
    ctx.beginPath();
    for (pts, 0..) |q, i| {
        if (i == 0) ctx.moveTo(x0 + q[0] * k, y0 + q[1] * k) else ctx.lineTo(x0 + q[0] * k, y0 + q[1] * k);
    }
    ctx.closePath();
    ctx.setFillStyle("#111");
    ctx.fill(null);
    ctx.setShadowColor("transparent");
    ctx.setStrokeStyle("#fff");
    ctx.setLineWidth(1.6 * zs);
    ctx.setLineJoin(.round);
    ctx.stroke();
    ctx.restore();
}

fn smoothstep(a: f64, b: f64, x: f64) f64 {
    const t = std.math.clamp((x - a) / (b - a), 0, 1);
    return t * t * (3 - 2 * t);
}

const Bubble = struct { x: f64, y: f64, w: f64, h: f64, r: f64 };

// A camera bubble: a soft shadow and a faint ring, as much as `lift` says.
fn drawCamera(ctx: web.CanvasRenderingContext2D, v: web.HTMLVideoElement, b: Bubble, lift: f64) void {
    const r = @max(0, @min(b.r, b.w / 2, b.h / 2));
    var buf: [48]u8 = undefined;
    ctx.save();
    if (lift > 0) {
        ctx.setShadowColor(std.mem.print(&buf, "rgba(0,0,0,{d:.3})", .{0.5 * lift}) catch "rgba(0,0,0,0.5)");
        ctx.setShadowBlur(0.04 * b.h + 8);
        ctx.setShadowOffsetY(0.01 * b.h);
    }
    ctx.beginPath();
    ctx.roundRect(b.x, b.y, b.w, b.h, r);
    ctx.setFillStyle("#000");
    ctx.fill(null);
    ctx.restore();

    ctx.save();
    ctx.beginPath();
    ctx.roundRect(b.x, b.y, b.w, b.h, r);
    ctx.clip(null);
    drawCover(ctx, v, b);
    ctx.restore();

    if (lift > 0) {
        ctx.save();
        ctx.beginPath();
        ctx.roundRect(b.x, b.y, b.w, b.h, r);
        ctx.setStrokeStyle(std.mem.print(&buf, "rgba(255,255,255,{d:.3})", .{0.18 * lift}) catch "rgba(255,255,255,0.18)");
        ctx.setLineWidth(@max(1, b.h * 0.006));
        ctx.stroke();
        ctx.restore();
    }
}

// Mirrored and cropped to fill, as the camera shows on screen.
fn drawCover(ctx: web.CanvasRenderingContext2D, v: web.HTMLVideoElement, b: Bubble) void {
    const vw: f64 = @floatFromInt(v.videoWidth());
    const vh: f64 = @floatFromInt(v.videoHeight());
    if (vw == 0 or vh == 0) return;
    const s = @max(b.w / vw, b.h / vh);
    const sw = b.w / s;
    const sh = b.h / s;
    ctx.translate(b.x + b.w, b.y);
    ctx.scale(-1, 1);
    ctx.drawImage9(v, (vw - sw) / 2, (vh - sh) / 2, sw, sh, 0, 0, b.w, b.h);
}

// --- Lip sync ---
// Frames reach the recording later than the microphone does: through a video element,
// the canvas and its stream. The microphone is delayed to match, by as much as the
// frames' capture times say they're late.

var screen_latency: f64 = 0;
var cam_latency: f64 = 0;
var cam_watching = false;

fn watchFrames(v: web.HTMLVideoElement, comptime f: fn ([]const js.Value) void) void {
    v.object().call(void, "requestVideoFrameCallback", .{js.Callback.fromFn(f, .{ .once = true })}) catch {};
}

fn onScreenFrame(args: []const js.Value) void {
    const c = cap orelse return;
    measureLatency(&screen_latency, args);
    watchFrames(c.video, onScreenFrame);
}

fn onCamFrame(args: []const js.Value) void {
    cam_watching = false;
    if (cap == null) return;
    const f = camera.feed() orelse return;
    measureLatency(&cam_latency, args);
    cam_watching = true;
    watchFrames(f.video, onCamFrame);
}

// From when a frame was captured to when it was shown, smoothed.
fn measureLatency(latency: *f64, args: []const js.Value) void {
    if (args.len < 2) return;
    const shown = args[0].float() catch return;
    const meta: js.Object = .{ .value = args[1] };
    const captured = (meta.get(?f64, "captureTime") catch return) orelse return;
    const d = shown - captured;
    if (d <= 0 or d > 1000) return;
    latency.* = if (latency.* == 0) d else latency.* * 0.9 + d * 0.1;
}

// The face matters most: the camera's lateness when it's on, else the screen's.
fn micDelay() f64 {
    const late = if (cam_latency > 0) cam_latency else if (screen_latency > 0) screen_latency else 80;
    // Plus a frame for the canvas to be drawn and taken into its stream.
    return std.math.clamp((late + 1000.0 / fps) / 1000, 0.02, 0.5);
}

// --- Recording ---

const Recorder = struct {
    recorder: web.MediaRecorder,
    mic: ?web.MediaStream,
    audio: ?web.AudioContext,
    chunks: js.Object,
    mime: []const u8,
};

var rec: ?Recorder = null;
var last_url: ?[]u8 = null;

pub fn startRecording(opts: Options, mic: bool) void {
    if (rec != null) return;
    want_record = true;
    want_mic = mic;
    ensure(opts);
}

fn beginRecording() void {
    if (!want_mic) return makeRecorder(null);
    const nav = web.window().navigator();
    defer nav.deinit();
    const devices = nav.mediaDevices();
    defer devices.deinit();
    // Cleaned up for speech: less echo, room and keyboard noise, a steady level.
    const p = devices.getUserMedia(.{ .audio = .{ .echoCancellation = true, .noiseSuppression = true, .autoGainControl = true } });
    defer p.deinit();
    p.then(.fromFn(onMic, .{ .once = true }), .fromFn(onNoMic, .{ .once = true }));
}

fn onMic(args: []const js.Value) void {
    makeRecorder(if (args.len > 0) web.MediaStream{ .h = args[0].dup() } else null);
}

fn onNoMic(_: []const js.Value) void {
    makeRecorder(null);
}

fn makeRecorder(mic: ?web.MediaStream) void {
    const c = cap orelse return;
    const stream = web.MediaStream.new();
    defer stream.deinit();
    stream.addTrack(c.track);
    var audio: ?web.AudioContext = null;
    if (mic) |m| {
        // mic > delay > a stream of its own, for the recorder.
        const ac = web.AudioContext.new(.{});
        audio = ac;
        ac.@"resume"().deinit();
        const src = ac.createMediaStreamSource(m);
        defer src.deinit();
        const delay = ac.createDelay(1);
        defer delay.deinit();
        const time = delay.delayTime();
        defer time.deinit();
        time.setValue(@floatCast(micDelay()));
        const dest = ac.createMediaStreamDestination();
        defer dest.deinit();
        src.connect(delay, null, null).deinit();
        delay.connect(dest, null, null).deinit();
        const delayed = dest.stream();
        defer delayed.deinit();
        const tracks: js.Object = .{ .value = delayed.getAudioTracks() };
        defer tracks.deinit();
        const n = tracks.get(u32, "length") catch 0;
        for (0..n) |i| {
            const t: web.MediaStreamTrack = .{ .h = tracks.value.at(i) };
            defer t.deinit();
            stream.addTrack(t);
        }
    }
    var mime: []const u8 = "";
    for (mime_types) |m| if (web.MediaRecorder.isTypeSupported(m)) {
        mime = m;
        break;
    };
    const recorder = web.MediaRecorder.new(stream, .{ .mimeType = mime, .videoBitsPerSecond = c.opts.bitrate });
    const Array = js.global.get(js.Object, "Array") catch return;
    defer Array.deinit();
    const chunks = Array.new(.{}) catch return;
    recorder.addEventListener("dataavailable", .fromFn(onData, .{}), null);
    recorder.addEventListener("stop", .fromFn(onRecorderStop, .{ .once = true }), null);
    rec = .{ .recorder = recorder, .mic = mic, .audio = audio, .chunks = chunks, .mime = mime };
    recorder.start(1000);
    emit(.record_start);
}

fn onData(args: []const js.Value) void {
    const r = rec orelse return;
    if (args.len == 0) return;
    const ev: web.BlobEvent = .{ .h = args[0] };
    const data = ev.data();
    defer data.deinit();
    if (data.size() > 0) r.chunks.call(void, "push", .{data}) catch {};
}

fn onRecorderStop(_: []const js.Value) void {
    const r = rec orelse return;
    rec = null;
    defer {
        r.recorder.deinit();
        r.chunks.deinit();
        if (r.audio) |ac| {
            ac.close().deinit();
            ac.deinit();
        }
    }
    const blob = web.Blob.new(r.chunks, .{ .type = if (r.mime.len > 0) r.mime else "video/webm" });
    defer blob.deinit();
    if (blob.size() > 0) download(blob, std.mem.indexOf(u8, r.mime, "mp4") != null);
    emit(.record_stop);
    teardownIfIdle();
}

pub fn stopRecording() void {
    const r = rec orelse return;
    if (r.mic) |m| {
        stopTracks(m);
        m.deinit();
        rec.?.mic = null;
    }
    const state = r.recorder.state();
    if (state != .inactive) r.recorder.stop() else onRecorderStop(&.{});
}

fn download(blob: web.Blob, mp4: bool) void {
    if (last_url) |u| {
        web.URL.revokeObjectURL(u);
        gpa.free(u);
        last_url = null;
    }
    const url = web.URL.createObjectURL(gpa, blob) catch return;
    last_url = url;
    const doc = web.document();
    defer doc.deinit();
    const a = doc.createElement("a", null).as(web.HTMLAnchorElement);
    defer a.deinit();
    a.setHref(url);
    // A name that sorts by time.
    const d = js.global.get(js.Object, "Date") catch return;
    defer d.deinit();
    const date = d.new(.{}) catch return;
    defer date.deinit();
    const iso = date.callAlloc(js.String, gpa, "toISOString", .{}) catch return;
    defer gpa.free(iso);
    var name: [64]u8 = undefined;
    const stamp = iso[0..@min(19, iso.len)];
    var clean: [19]u8 = undefined;
    for (stamp, 0..) |ch, i| clean[i] = if (ch == 'T' or ch == ':') '-' else ch;
    a.setDownload(std.mem.print(&name, "ziex-{s}.{s}", .{ clean[0..stamp.len], if (mp4) "mp4" else "webm" }) catch "ziex.webm");
    a.click();
}

// --- Presenting ---

var presenter: ?web.Window = null;
// The presenter window's canvas: each frame is copied straight in, which is quicker than
// a video element playing the canvas's stream, as that buffers.
var presenter_ctx: ?web.CanvasRenderingContext2D = null;

/// Opens a window showing the output, for a meeting app to share. A browser may block the
/// window when the share picker took a while; then a second call opens it, the capture
/// already running.
pub fn startPresenting(opts: Options) void {
    if (presenter) |l| return l.focus();
    want_present = true;
    ensure(opts);
}

fn openPresenter() void {
    const c = if (cap) |*c| c else return;
    const win = web.window();
    defer win.deinit();
    // Near the output's own size in device pixels, so a shared window keeps its detail.
    const dpr = win.devicePixelRatio();
    const screen = win.screen();
    defer screen.deinit();
    const cw = @as(f64, @floatFromInt(c.canvas.width())) / dpr;
    const ch = @as(f64, @floatFromInt(c.canvas.height())) / dpr;
    const fit = @min(1, @as(f64, @floatFromInt(screen.availWidth())) * 0.9 / cw, @as(f64, @floatFromInt(screen.availHeight())) * 0.9 / ch);
    var buf: [64]u8 = undefined;
    const features = std.mem.print(&buf, "popup,width={d:.0},height={d:.0}", .{ cw * fit, ch * fit }) catch "popup";
    const h = win.open("", "ziex-presenter", features);
    if (h.typeOf() != .object) {
        h.deinit();
        // The capture keeps running a while, so a second click opens the window at once.
        c.idle_until = now() + 30_000;
        return emit(.present_blocked);
    }
    c.idle_until = 0;
    const popup: web.Window = .{ .h = h };
    const doc = popup.document();
    defer doc.deinit();
    doc.setTitle("Ziex output");
    const body = doc.body() orelse return;
    defer body.deinit();
    body.setInnerHTML("");
    const bstyle = body.style();
    bstyle.setCssText("margin:0;background:#000;height:100vh;overflow:hidden");
    bstyle.deinit();
    const canvas = doc.createElement("canvas", null).as(web.HTMLCanvasElement);
    defer canvas.deinit();
    canvas.setWidth(c.canvas.width());
    canvas.setHeight(c.canvas.height());
    const cstyle = canvas.style();
    cstyle.setCssText("width:100%;height:100%;object-fit:contain;display:block");
    cstyle.deinit();
    _ = body.appendChild(canvas);
    // Desynchronized: frames go to the screen without waiting on the page's compositing.
    presenter_ctx = .{ .h = canvas.getContext("2d", .{ .alpha = false, .desynchronized = true }) };
    presenter = popup;
    emit(.present_start);
}

pub fn stopPresenting() void {
    const l = presenter orelse return;
    presenter = null;
    if (presenter_ctx) |p| p.deinit();
    presenter_ctx = null;
    if (!l.closed()) l.close();
    l.deinit();
    emit(.present_stop);
    teardownIfIdle();
}

pub fn isRecording() bool {
    return rec != null;
}

pub fn isPresenting() bool {
    return presenter != null;
}
