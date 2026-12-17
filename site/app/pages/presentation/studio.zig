// The deck's studio: a floating camera and the studio's keys to record or present with
// the whole deck. The embedded playground leaves its own camera off and sends its builds
// to Ziggy here.
const std = @import("std");
const zx = @import("zx");
const studio = @import("../components/studio/studio.zig");

const web = zx.client.web;
const js = zx.client.js;
const gpa = zx.allocator;

const Prefs = struct {
    camera: bool = false,
    ziggy: studio.ZiggyPlace = .off,
    shape: studio.Shape = .circle,
    talk: bool = true,
    zoom: bool = true,
};

const store_key = "ziex-studio-deck";
var prefs: Prefs = .{};
var host: ?web.HTMLElement = null;
var toast_el: ?web.HTMLElement = null;
var toast_timer: ?i32 = null;

pub fn setup() void {
    load();
    studio.exposeBridge();
    studio.compositor.on_status = onStatus;
    studio.camera.on_error = onCameraError;
    const doc = web.document();
    defer doc.deinit();
    doc.addEventListener("keydown", .fromFn(onKey, .{}), null);
    apply();
}

fn load() void {
    const win = web.window();
    defer win.deinit();
    const storage = win.localStorage();
    defer storage.deinit();
    const raw = (storage.getItem(gpa, store_key) catch return) orelse return;
    defer gpa.free(raw);
    const parsed = std.json.parseFromSlice(Prefs, gpa, raw, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    prefs = parsed.value;
}

fn save() void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    std.json.Stringify.value(prefs, .{}, &out.writer) catch return;
    const win = web.window();
    defer win.deinit();
    const storage = win.localStorage();
    defer storage.deinit();
    storage.setItem(store_key, out.written());
}

fn apply() void {
    if (!prefs.camera) {
        studio.hideCamera();
        if (host) |h| {
            h.remove();
            h.deinit();
            host = null;
        }
        return;
    }
    const doc = web.document();
    defer doc.deinit();
    const h = host orelse blk: {
        const el = doc.createElement("div", null).as(web.HTMLElement);
        if (doc.body()) |body| {
            defer body.deinit();
            _ = body.appendChild(el);
        }
        host = el;
        break :blk el;
    };
    var buf: [96]u8 = undefined;
    h.setClassName(std.mem.print(&buf, "studio-deck-cam{s}{s}", .{
        if (prefs.shape == .circle) " is-circle" else "",
        if (prefs.ziggy == .top) " has-ziggy-top" else "",
    }) catch "studio-deck-cam");
    studio.showCamera(h.as(web.Element), prefs.shape, prefs.ziggy);
}

// The whole viewport at 1440p; only the demo's playground zooms, so slides stay still.
fn options() studio.Options {
    return .{
        .width = 2560,
        .height = 1440,
        .zoom = if (prefs.zoom) 1.6 else 1,
        .talk_after_ms = if (prefs.talk) 4000 else 0,
        .zoom_within = ".deck-demo-frame",
        .camera_float = .zoomed,
        .float_corner = .br,
        .float_size = 0.28,
        .bitrate = 16_000_000,
    };
}

fn next(comptime E: type, v: E) E {
    const fields = @typeInfo(E).@"enum".field_names;
    const i = @intFromEnum(v);
    return @enumFromInt(if (i + 1 >= fields.len) 0 else i + 1);
}

fn onKey(args: []const js.Value) void {
    if (args.len == 0) return;
    const ev: web.KeyboardEvent = .{ .h = args[0] };
    const action = studio.shortcut(ev) orelse return;
    ev.preventDefault();
    var buf: [64]u8 = undefined;
    switch (action) {
        .camera => {
            prefs.camera = !prefs.camera;
            toast(if (prefs.camera) "Camera on" else "Camera off");
        },
        .ziggy => {
            prefs.ziggy = next(studio.ZiggyPlace, prefs.ziggy);
            toast(std.mem.print(&buf, "Ziggy: {t}", .{prefs.ziggy}) catch "Ziggy");
        },
        .shape => {
            prefs.shape = switch (prefs.shape) {
                .circle => .rounded,
                .rounded => .square,
                else => .circle,
            };
            toast(std.mem.print(&buf, "Camera: {t}", .{prefs.shape}) catch "Camera");
        },
        .talk => {
            prefs.talk = !prefs.talk;
            toast(if (prefs.talk) "Talking view on, from the next capture" else "Talking view off, from the next capture");
        },
        .zoom => {
            prefs.zoom = !prefs.zoom;
            toast(if (prefs.zoom) "Auto zoom on, from the next capture" else "Auto zoom off, from the next capture");
        },
        .record => return if (studio.isRecording()) studio.stopRecording() else studio.startRecording(options(), true),
        .present => return if (studio.isPresenting()) studio.stopPresenting() else studio.startPresenting(options()),
        .help => return toast(studio.help),
        .controls => return toggleHud(),
    }
    save();
    apply();
}

// The slide counter and progress bar, kept out of a recording.
fn toggleHud() void {
    const doc = web.document();
    defer doc.deinit();
    const deck = doc.querySelector(".deck") orelse return;
    defer deck.deinit();
    const list = deck.classList();
    defer list.deinit();
    toast(if (list.toggle("deck--clean", null)) "Controls hidden: H shows them" else "Controls shown");
}

fn onStatus(s: studio.Status) void {
    toast(switch (s) {
        .record_start => "Recording",
        .record_stop => "Recording stopped",
        .present_start => "Presenting: share the \u{201c}Ziex output\u{201d} window",
        .present_stop => "Stopped presenting",
        .present_blocked => "Press P again to open the output window",
        .failed => "Couldn't capture this tab",
    });
}

fn onCameraError() void {
    prefs.camera = false;
    save();
    apply();
    toast("Couldn't open the camera");
}

fn toast(text: []const u8) void {
    const doc = web.document();
    defer doc.deinit();
    const el = toast_el orelse blk: {
        const e = doc.createElement("div", null).as(web.HTMLElement);
        e.setClassName("studio-toast");
        if (doc.body()) |body| {
            defer body.deinit();
            _ = body.appendChild(e);
        }
        toast_el = e;
        break :blk e;
    };
    el.setTextContent(text);
    const style = el.style();
    defer style.deinit();
    style.setProperty("opacity", "1", null);
    const win = web.window();
    defer win.deinit();
    if (toast_timer) |t| win.clearTimeout(t);
    toast_timer = win.setTimeout(js.Callback.fromFn(hideToast, .{ .once = true }), 1600, .{});
}

fn hideToast(_: []const js.Value) void {
    toast_timer = null;
    const el = toast_el orelse return;
    const style = el.style();
    defer style.deinit();
    style.setProperty("opacity", "0", null);
}
