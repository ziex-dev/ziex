// Slide navigation: keyboard, HUD buttons, progress and `#n` deep links.
const std = @import("std");
const zx = @import("zx");

const web = zx.client.web;
const js = zx.client.js;
const canvas = @import("../home/canvas.zig");
const gpa = zx.allocator;

const max_slides = 32;

var slides: [max_slides]web.Element = undefined;
var ratios: [max_slides]f64 = @splat(0);
var n_slides: usize = 0;
var current: usize = 0;

pub fn setup() void {
    const doc = web.document();
    defer doc.deinit();
    const list = doc.querySelectorAll(".slide");
    defer list.deinit();
    for (0..@min(list.length(), max_slides)) |i| {
        const node = list.item(@intCast(i)) orelse continue;
        slides[n_slides] = node.as(web.Element);
        n_slides += 1;
    }
    if (n_slides == 0) return;

    doc.addEventListener("keydown", .fromFn(onKey, .{}), null);
    doc.addEventListener("click", .fromFn(onClick, .{}), null);

    const thresholds = comptime blk: {
        var t: [11]f64 = undefined;
        for (&t, 0..) |*v, i| v.* = @as(f64, @floatFromInt(i)) / 10;
        break :blk t;
    };
    const io = web.IntersectionObserver.new(.fromFn(onIntersect, .{}), .{ .threshold = &thresholds });
    for (slides[0..n_slides]) |s| io.observe(s);
    render();
}

fn go(index: usize) void {
    if (index >= n_slides) return;
    slides[index].scrollIntoView(.{ .behavior = "smooth", .block = "start" }).deinit();
}

fn onKey(args: []const js.Value) void {
    if (args.len == 0) return;
    const ev: web.KeyboardEvent = .{ .h = args[0] };
    if (ev.metaKey() or ev.ctrlKey() or ev.altKey() or isTyping()) return;
    const key = ev.key(gpa) catch return;
    defer gpa.free(key);

    const eql = std.mem.eql;
    if (eql(u8, key, "ArrowRight") or eql(u8, key, "PageDown")) {
        go(current + 1);
    } else if (eql(u8, key, " ")) {
        replay();
    } else if (eql(u8, key, "ArrowLeft") or eql(u8, key, "PageUp")) {
        if (current > 0) go(current - 1);
    } else if (eql(u8, key, "Home")) {
        go(0);
    } else if (eql(u8, key, "End")) {
        go(n_slides - 1);
    } else if (eql(u8, key, "f")) {
        toggleFullscreen();
    } else return;
    ev.preventDefault();
}

// Leave keys alone while a field (or radio tab) has focus.
// Animations play once; Space restarts the current slide's canvases and CSS animations.
fn replay() void {
    if (current >= n_slides) return;
    const slide = slides[current];
    canvas.replay(slide);
    const anims = slide.getAnimations(.{ .subtree = true });
    for (0..anims.len()) |i| {
        const a: web.Animation = .{ .h = anims.at(i) };
        defer a.deinit();
        a.cancel();
        a.play();
    }
}

fn isTyping() bool {
    const doc = web.document();
    defer doc.deinit();
    const el = doc.activeElement() orelse return false;
    defer el.deinit();
    if (el.as(web.HTMLElement).isContentEditable()) return true;
    const tag = el.tagName(gpa) catch return false;
    defer gpa.free(tag);
    return std.mem.eql(u8, tag, "INPUT") or std.mem.eql(u8, tag, "TEXTAREA") or std.mem.eql(u8, tag, "SELECT");
}

fn onClick(args: []const js.Value) void {
    if (args.len == 0) return;
    const ev: web.Event = .{ .h = args[0] };
    const target = ev.target() orelse return;
    defer target.deinit();
    const button = target.as(web.Element).closest("[data-deck]") orelse return;
    defer button.deinit();
    const action = (button.getAttribute(gpa, "data-deck") catch return) orelse return;
    defer gpa.free(action);

    if (std.mem.eql(u8, action, "next")) {
        go(current + 1);
    } else if (std.mem.eql(u8, action, "prev")) {
        if (current > 0) go(current - 1);
    } else if (std.mem.eql(u8, action, "fullscreen")) {
        toggleFullscreen();
    }
}

fn toggleFullscreen() void {
    const doc = web.document();
    defer doc.deinit();
    if (doc.fullscreenElement()) |el| {
        el.deinit();
        doc.exitFullscreen().deinit();
        return;
    }
    const root = doc.documentElement() orelse return;
    defer root.deinit();
    root.requestFullscreen(null).deinit();
}

fn onIntersect(args: []const js.Value) void {
    if (args.len == 0) return;
    const entries = args[0];
    for (0..entries.len()) |i| {
        const entry: web.IntersectionObserverEntry = .{ .h = entries.at(i) };
        defer entry.deinit();
        const target = entry.target();
        defer target.deinit();
        for (slides[0..n_slides], 0..) |s, j| {
            if (s.isSameNode(target)) ratios[j] = if (entry.isIntersecting()) entry.intersectionRatio() else 0;
        }
    }
    var best: usize = current;
    var best_ratio: f64 = 0;
    for (ratios[0..n_slides], 0..) |r, j| {
        if (r > best_ratio) {
            best_ratio = r;
            best = j;
        }
    }
    if (best == current) return;
    current = best;
    render();

    var buf: [8]u8 = undefined;
    const hash = std.fmt.bufPrint(&buf, "#{d}", .{current + 1}) catch return;
    const win = web.window();
    defer win.deinit();
    const history = win.history();
    defer history.deinit();
    history.replaceState(null, "", hash);
}

fn render() void {
    const doc = web.document();
    defer doc.deinit();
    var buf: [48]u8 = undefined;

    if (doc.querySelector(".deck-count")) |count| {
        defer count.deinit();
        count.setTextContent(std.fmt.bufPrint(&buf, "{d} / {d}", .{ current + 1, n_slides }) catch return);
    }
    if (doc.querySelector(".deck-progress")) |bar| {
        defer bar.deinit();
        const progress = @as(f64, @floatFromInt(current + 1)) / @as(f64, @floatFromInt(n_slides));
        bar.setAttribute("style", std.fmt.bufPrint(&buf, "--progress: {d:.4}", .{progress}) catch return);
    }
}
