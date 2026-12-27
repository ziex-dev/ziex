// Browser helpers for the studio; every one is a no-op on the server.
const std = @import("std");
const zx = @import("zx");

const js = zx.client.js;
const web = zx.client.web;
const gpa = zx.allocator;
const is_client = zx.platform.isClient();

// Runs jobs one at a time, after the current event and its render: some suspend the page (JSPI),
// others need what the render put on it.
pub const queue = struct {
    var jobs: [16]*const fn () void = undefined;
    var len: usize = 0;
    var busy = false;

    pub fn push(job: *const fn () void) void {
        if (comptime !is_client) return;
        for (jobs[0..len]) |j| if (j == job) return;
        if (len == jobs.len) return;
        jobs[len] = job;
        len += 1;
        if (busy) return;
        busy = true;
        _ = web.window().setTimeout(js.Callback.fromFn(pump, .{ .once = true }), 0, .{});
    }

    fn pump(_: []const js.Value) void {
        defer busy = false;
        while (len > 0) {
            const job = jobs[0];
            std.mem.copyForwards(*const fn () void, jobs[0 .. len - 1], jobs[1..len]);
            len -= 1;
            job();
        }
    }
};

// `name` of the closest element to the event that has it. Caller frees.
pub fn attribute(e: zx.client.Event, comptime name: []const u8) ?[]const u8 {
    if (comptime !is_client) return null;
    const event: js.Object = .{ .value = @fromBackingInt(e.source.ref) };
    const target = event.get(js.Object, "target") catch return null;
    defer target.deinit();
    const el: web.Element = .{ .h = target.value };
    const owner = el.closest("[" ++ name ++ "]") orelse return null;
    defer owner.deinit();
    return owner.getAttribute(gpa, name) catch null;
}

pub fn byId(comptime T: type, id: []const u8) ?T {
    if (comptime !is_client) return null;
    const doc = web.document();
    defer doc.deinit();
    return (doc.getElementById(id) orelse return null).as(T);
}

// A number property of the element whose handler runs, e.g. `scrollTop`.
pub fn property(e: zx.client.Event, name: []const u8) f64 {
    if (comptime !is_client) return 0;
    const el = e.currentTarget() orelse return 0;
    defer el.deinit();
    return el.get(f64, name) catch 0;
}

// Not `navigator.clipboard`, which devtools panels aren't allowed to use.
pub fn copy(text: []const u8) bool {
    if (comptime !is_client) return false;
    const doc = web.document();
    defer doc.deinit();
    const body = doc.body() orelse return false;
    defer body.deinit();
    const area = doc.createElement("textarea", null).as(web.HtmlTextAreaElement);
    defer area.deinit();
    area.setValue(text);
    const style = area.style();
    defer style.deinit();
    style.setProperty("position", "fixed", null);
    style.setProperty("opacity", "0", null);
    _ = body.appendChild(area).deinit();
    area.select();
    const ok = doc.execCommand("copy", null, null);
    area.remove();
    return ok;
}

pub fn download(name: []const u8, mime: []const u8, text: []const u8) void {
    if (comptime !is_client) return;
    save(name, mime, text) catch |err| std.log.warn("download: {t}", .{err});
}

fn save(name: []const u8, mime: []const u8, text: []const u8) !void {
    const Blob = try js.global.get(js.Object, "Blob");
    defer Blob.deinit();
    const blob = try Blob.new(.{ .{text}, .{ .type = mime } });
    defer blob.deinit();
    const URL = try js.global.get(js.Object, "URL");
    defer URL.deinit();
    const url = try URL.call(js.Object, "createObjectURL", .{blob});
    defer url.deinit();
    const doc = web.document();
    defer doc.deinit();
    const a = doc.createElement("a", null);
    defer a.deinit();
    const link: js.Object = .{ .value = a.h };
    try link.set("href", url);
    try link.set("download", name);
    try link.call(void, "click", .{});
    // The click has started the download by now.
    try URL.call(void, "revokeObjectURL", .{url});
}

pub fn hidden() bool {
    if (comptime !is_client) return false;
    const doc = web.document();
    defer doc.deinit();
    return doc.hidden();
}

pub fn nowMs() i64 {
    if (comptime !is_client) return 0;
    const date = js.global.get(js.Object, "Date") catch return 0;
    defer date.deinit();
    return @intFromFloat(date.call(f64, "now", .{}) catch 0);
}
