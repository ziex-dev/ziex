// The studio: a camera with Ziggy, and recording or presenting with auto zoom, a
// floating camera and a talking view. The playground and the deck both use it.
const std = @import("std");
const zx = @import("zx");

pub const camera = @import("camera.zig");
pub const compositor = @import("compositor.zig");
pub const ziggy = @import("ziggy.zig");

const web = zx.client.web;
const js = zx.client.js;
const gpa = zx.allocator;

pub const Options = compositor.Options;
pub const Status = compositor.Status;
pub const Shape = camera.Shape;
pub const ZiggyPlace = camera.ZiggyPlace;
pub const Mood = ziggy.Mood;

pub const showCamera = camera.show;
pub const hideCamera = camera.hide;
pub const startRecording = compositor.startRecording;
pub const stopRecording = compositor.stopRecording;
pub const startPresenting = compositor.startPresenting;
pub const stopPresenting = compositor.stopPresenting;
pub const isRecording = compositor.isRecording;
pub const isPresenting = compositor.isPresenting;

pub fn react(mood: Mood, detail: []const u8) void {
    camera.react(mood, detail);
}

// --- Shortcuts, the same on every page ---

pub const Action = enum { camera, ziggy, shape, talk, zoom, record, present, controls, help };

pub const help = "C camera · Z Ziggy · S shape · T talking view · A auto zoom · R record · P present · H hide controls";

/// The studio action for a key press, unless a field or the editor has focus.
pub fn shortcut(ev: web.KeyboardEvent) ?Action {
    if (ev.metaKey() or ev.ctrlKey() or ev.altKey() or typing()) return null;
    const key = ev.key(gpa) catch return null;
    defer gpa.free(key);
    if (key.len != 1) return null;
    return switch (std.ascii.toLower(key[0])) {
        'c' => .camera,
        'z' => .ziggy,
        's' => .shape,
        't' => .talk,
        'a' => .zoom,
        'r' => .record,
        'p' => .present,
        'h' => .controls,
        '?' => .help,
        else => null,
    };
}

fn typing() bool {
    const doc = web.document();
    defer doc.deinit();
    const el = doc.activeElement() orelse return false;
    defer el.deinit();
    if (el.as(web.HTMLElement).isContentEditable()) return true;
    if (el.closest(".cm-editor")) |ed| {
        ed.deinit();
        return true;
    }
    const tag = el.tagName(gpa) catch return false;
    defer gpa.free(tag);
    for ([_][]const u8{ "INPUT", "TEXTAREA", "SELECT", "IFRAME" }) |t| if (std.mem.eql(u8, tag, t)) return true;
    return false;
}

// --- The deck's Ziggy, for the playground it embeds ---

/// Lets a same-origin frame's builds reach this page's Ziggy (`ZiexStudio.react`).
pub fn exposeBridge() void {
    const Object = js.global.get(js.Object, "Object") catch return;
    defer Object.deinit();
    const bridge = Object.new(.{}) catch return;
    defer bridge.deinit();
    bridge.set("react", js.Callback.fromFn(onBridge, .{})) catch return;
    js.global.set("ZiexStudio", bridge) catch {};
}

fn onBridge(args: []const js.Value) void {
    if (args.len < 2) return;
    const name = args[0].string(gpa) catch return;
    defer gpa.free(name);
    const detail = args[1].string(gpa) catch return;
    defer gpa.free(detail);
    react(std.meta.stringToEnum(Mood, name) orelse return, detail);
}

/// Sends a build's reaction to the page around this one, if it has a studio.
pub fn reactInParent(mood: Mood, detail: []const u8) void {
    const parent = (js.global.get(?js.Object, "parent") catch return) orelse return;
    defer parent.deinit();
    const bridge = (parent.get(?js.Object, "ZiexStudio") catch return) orelse return;
    defer bridge.deinit();
    bridge.call(void, "react", .{ @tagName(mood), detail }) catch {};
}
