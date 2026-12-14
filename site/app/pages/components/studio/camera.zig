// The studio's camera feed, shown in a host element the page gives it.
const std = @import("std");
const zx = @import("zx");
const ziggy = @import("ziggy.zig");

const web = zx.client.web;
const js = zx.client.js;
const gpa = zx.allocator;

pub const Shape = enum { square, rounded, round, circle };
pub const ZiggyPlace = enum { off, top, bottom };

// stage (fills the host) > box (the frame's size) > frame (clips the video) + Ziggy
var stage: ?web.HTMLElement = null;
var box: ?web.HTMLElement = null;
var frame: ?web.HTMLElement = null;
var video: ?web.HTMLVideoElement = null;
var stream: ?web.MediaStream = null;
// Bumped on hide, so a request still pending when the camera is turned off is dropped.
var gen: u32 = 0;
var pending = false;
var pending_gen: u32 = 0;
var shown_shape: ?Shape = null;
var shown_place: ZiggyPlace = .off;

// Looked up when the camera is shown, not each frame: computed styles force a style pass.
var radius_frac: f64 = 0;
var circle = false;
var background: [48]u8 = undefined;
var background_len: usize = 0;

/// Told when the camera can't be opened.
pub var on_error: ?*const fn () void = null;
/// Told when the list of cameras changes.
pub var on_devices: ?*const fn () void = null;

pub const Device = struct { id: []const u8, label: []const u8 };
var device_list: std.ArrayList(Device) = .empty;
// The camera to use; empty for the browser's default.
var device_buf: [256]u8 = undefined;
var device_len: usize = 0;
// The device changed while a request was out: ask again once it's back.
var restart = false;
var watching = false;
// The chosen camera couldn't be opened, so the default is used until another is chosen.
var device_failed = false;

/// Streams the camera into `host`, as `shape`, with Ziggy at `place`.
pub fn show(host: web.Element, shape: Shape, place: ZiggyPlace) void {
    const doc = web.document();
    defer doc.deinit();
    if (stage == null) {
        const s = doc.createElement("div", null).as(web.HTMLElement);
        const b = doc.createElement("div", null).as(web.HTMLElement);
        b.setClassName("studio-camera-box");
        const f = doc.createElement("div", null).as(web.HTMLElement);
        f.setClassName("studio-camera-frame");
        const v = doc.createElement("video", null).as(web.HTMLVideoElement);
        v.setClassName("studio-camera-video");
        v.setAutoplay(true);
        v.setMuted(true);
        v.setPlaysInline(true);
        _ = f.appendChild(v);
        _ = b.appendChild(f);
        _ = s.appendChild(b);
        stage = s;
        box = b;
        frame = f;
        video = v;
    }
    const s = stage.?;
    var buf: [96]u8 = undefined;
    s.setClassName(std.mem.print(&buf, "studio-camera-stage studio-camera--{t} studio-camera-ziggy--{t}", .{ shape, place }) catch "studio-camera-stage");
    const moved = !host.contains(s);
    if (moved) _ = host.appendChild(s);
    if (moved or shown_shape != shape) measure(host);
    shown_shape = shape;

    if (place != shown_place or moved) {
        shown_place = place;
        switch (place) {
            .off => ziggy.hide(.camera),
            .top, .bottom => ziggy.show(.camera, .{ .h = box.?.h.dup() }, if (place == .top) .top else .bottom),
        }
    }

    if (stream != null or pending) return;
    request();
}

fn request() void {
    pending = true;
    pending_gen = gen;
    const md = mediaDevices();
    defer md.deinit();
    const size = .{ .width = .{ .ideal = 1280 }, .height = .{ .ideal = 720 } };
    const p = if (device_len > 0 and !device_failed)
        md.getUserMedia(.{ .video = .{ .deviceId = .{ .exact = device_buf[0..device_len] }, .width = size.width, .height = size.height }, .audio = false })
    else
        md.getUserMedia(.{ .video = size, .audio = false });
    defer p.deinit();
    p.then(.fromFn(onStream, .{ .once = true }), .fromFn(onStreamError, .{ .once = true }));
}

fn mediaDevices() web.MediaDevices {
    const win = web.window();
    const nav = win.navigator();
    defer nav.deinit();
    return nav.mediaDevices();
}

fn onStream(args: []const js.Value) void {
    pending = false;
    if (args.len == 0) return;
    const s: web.MediaStream = .{ .h = args[0].dup() };
    if (pending_gen != gen) return stopStream(s);
    if (restart) {
        restart = false;
        stopStream(s);
        return request();
    }
    stream = s;
    if (video) |v| v.setSrcObject(s);
    // Labels are only given once the camera is allowed.
    listDevices();
}

fn onStreamError(_: []const js.Value) void {
    pending = false;
    if (pending_gen != gen) return;
    if (restart) {
        restart = false;
        return request();
    }
    // The chosen camera is gone: back to the default.
    if (device_len > 0 and !device_failed) {
        device_failed = true;
        return request();
    }
    if (on_error) |f| f();
}

fn stopStream(s: web.MediaStream) void {
    const tracks: js.Object = .{ .value = s.getTracks() };
    defer tracks.deinit();
    const n = tracks.get(u32, "length") catch 0;
    for (0..n) |i| {
        const t: web.MediaStreamTrack = .{ .h = tracks.value.at(i) };
        defer t.deinit();
        t.stop();
    }
    s.deinit();
}

pub fn hide() void {
    gen +%= 1;
    if (stream) |s| stopStream(s);
    stream = null;
    ziggy.hide(.camera);
    shown_place = .off;
    shown_shape = null;
    if (video) |v| v.setSrcObject(null);
    if (stage) |s| s.remove();
}

/// Uses the camera with this id (from `devices`), or the default for "".
pub fn setDevice(id: []const u8) void {
    if (std.mem.eql(u8, id, device_buf[0..device_len]) or id.len > device_buf.len) return;
    @memcpy(device_buf[0..id.len], id);
    device_len = id.len;
    device_failed = false;
    if (pending) {
        restart = true;
    } else if (stream) |s| {
        stopStream(s);
        stream = null;
        request();
    }
}

/// The cameras found so far; unlabeled until one is allowed.
pub fn devices() []const Device {
    return device_list.items;
}

/// Looks for cameras now and whenever one is plugged in or out.
pub fn listDevices() void {
    const md = mediaDevices();
    defer md.deinit();
    if (!watching) {
        watching = true;
        md.addEventListener("devicechange", .fromFn(onDeviceChange, .{}), null);
    }
    const p = md.enumerateDevices();
    defer p.deinit();
    p.then(.fromFn(onDevices, .{ .once = true }), .fromFn(onDevicesError, .{ .once = true }));
}

fn onDeviceChange(_: []const js.Value) void {
    listDevices();
}

fn onDevicesError(_: []const js.Value) void {}

fn onDevices(args: []const js.Value) void {
    if (args.len == 0) return;
    for (device_list.items) |d| {
        gpa.free(d.id);
        gpa.free(d.label);
    }
    device_list.clearRetainingCapacity();
    const list: js.Object = .{ .value = args[0] };
    const n = list.get(u32, "length") catch 0;
    for (0..n) |i| {
        const info: js.Object = .{ .value = list.value.at(i) };
        defer info.deinit();
        const kind = info.getAlloc(js.String, gpa, "kind") catch continue;
        defer gpa.free(kind);
        if (!std.mem.eql(u8, kind, "videoinput")) continue;
        const id = info.getAlloc(js.String, gpa, "deviceId") catch continue;
        // Without permission, ids are blank and there's nothing to choose.
        if (id.len == 0) {
            gpa.free(id);
            continue;
        }
        const label = info.getAlloc(js.String, gpa, "label") catch "";
        device_list.append(gpa, .{ .id = id, .label = label }) catch {
            gpa.free(id);
            gpa.free(label);
        };
    }
    if (on_devices) |f| f();
}

pub fn react(mood: ziggy.Mood, detail: []const u8) void {
    ziggy.react(.camera, mood, detail);
}

pub fn active() bool {
    return stream != null;
}

// The frame's radius (as a share of its width) and the host's background.
fn measure(host: web.Element) void {
    const b = box orelse return;
    const w: f64 = @floatFromInt(@max(1, b.clientWidth()));
    const r = ziggy.frameRadius(b, w);
    radius_frac = r / w;
    circle = shown_shape == .circle or radius_frac >= 0.49;
    background_len = 0;
    const win = web.window();
    defer win.deinit();
    var el: ?web.Element = .{ .h = host.h.dup() };
    while (el) |e| {
        defer e.deinit();
        const cs = win.getComputedStyle(e, null);
        defer cs.deinit();
        const bg = cs.getPropertyValue(gpa, "background-color") catch "";
        defer if (bg.len > 0) gpa.free(bg);
        if (bg.len > 0 and !std.mem.eql(u8, bg, "transparent") and !std.mem.endsWith(u8, bg, ", 0)") and bg.len <= background.len) {
            @memcpy(background[0..bg.len], bg);
            background_len = bg.len;
            return;
        }
        el = e.parentElement();
    }
}

pub const Rect = struct { left: f64, top: f64, width: f64, height: f64 };

pub fn rectOf(el: anytype) Rect {
    const r = el.getBoundingClientRect();
    defer r.deinit();
    return .{ .left = r.left(), .top = r.top(), .width = r.width(), .height = r.height() };
}

pub const Feed = struct {
    video: web.HTMLVideoElement,
    /// The video's frame on screen, and its corner radius.
    rect: Rect,
    radius: f64,
    circle: bool,
    /// The whole host (Ziggy included) and its background, to blank it out.
    area: Rect,
    background: []const u8,
};

/// The live camera and where it sits on screen, for the compositor.
pub fn feed() ?Feed {
    _ = stream orelse return null;
    const v = video orelse return null;
    const f = frame orelse return null;
    const s = stage orelse return null;
    if (v.videoWidth() == 0 or !f.isConnected()) return null;
    const rect = rectOf(f);
    if (rect.width == 0 or rect.height == 0) return null;
    const host = s.parentElement() orelse return null;
    defer host.deinit();
    return .{
        .video = v,
        .rect = rect,
        .radius = radius_frac * rect.width,
        .circle = circle,
        .area = rectOf(host),
        .background = if (background_len > 0) background[0..background_len] else "#000",
    };
}
