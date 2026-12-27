/// What is said next to the text: hovers, problems, short messages, and the signature of
/// the call being written.
const Tip = @This();

const std = @import("std");
const core = @import("core");
const dom = @import("dom.zig");
const html = @import("html.zig");
const markdown = @import("markdown.zig");
const popup = @import("popup.zig");
const features = @import("features.zig");
const View = @import("View.zig");
const Element = dom.Element;
const gpa = dom.gpa;

view: *View,
hover: ?Element = null,
hover_listeners: dom.Listeners = .{},
// What it's about; the pointer may move over it.
span: features.Span = .{ .from = 0, .to = 0 },
hover_ticket: ?features.Ticket = null,
hover_pos: u32 = 0,
x: f64 = 0,
y: f64 = 0,
show_timer: dom.Timer(Tip, pointerRested) = .{},
close_timer: dom.Timer(Tip, closeHover) = .{},

signature: ?Element = null,
signature_ticket: ?features.Ticket = null,

pub fn deinit(self: *Tip) void {
    self.show_timer.stop();
    self.closeHover();
    self.closeSignature();
}

pub fn close(self: *Tip) bool {
    const any = self.hover != null or self.signature != null;
    self.show_timer.stop();
    self.closeHover();
    self.closeSignature();
    return any;
}

pub fn closeHover(self: *Tip) void {
    self.close_timer.stop();
    self.hover_ticket = null;
    self.hover_listeners.deinit();
    self.hover_listeners = .{};
    if (self.hover) |el| {
        el.remove();
        el.deinit();
    }
    self.hover = null;
}

pub fn closeSignature(self: *Tip) void {
    self.signature_ticket = null;
    if (self.signature) |el| {
        el.remove();
        el.deinit();
    }
    self.signature = null;
}

// --- Hovers --- //

pub fn pointerAt(self: *Tip, x: f64, y: f64) void {
    self.x = x;
    self.y = y;
    if (self.hover != null and !self.close_timer.running()) self.close_timer.start(self, 300);
    self.show_timer.start(self, 350);
}

fn pointerRested(self: *Tip) void {
    const v = self.view;
    const b = v.buffer orelse return;
    if (v.completion.active() or v.drawn_version != b.model.version) return;
    const at = v.hit(self.x, self.y) orelse return;
    if (!at.on_text) return;
    if (self.hover != null and at.pos >= self.span.from and at.pos <= self.span.to) return self.close_timer.stop();
    self.about(at.pos);
}

pub fn askHover(self: *Tip, pos: u32) bool {
    if (self.view.buffer == null) return false;
    self.about(pos);
    return true;
}

fn about(self: *Tip, pos: u32) void {
    const v = self.view;
    self.closeHover();
    self.showProblems(pos);
    const p = v.provides(.hover) orelse return;
    const f = p.hover orelse return;
    self.hover_ticket = v.ticket();
    self.hover_pos = pos;
    f(p.ctx, v, self.hover_ticket.?, pos);
}

fn writeProblems(self: *Tip, w: *std.Io.Writer, pos: u32) !?features.Span {
    const b = self.view.buffer orelse return null;
    var span: ?features.Span = null;
    for (b.problems.items) |p| {
        if (pos < p.from or pos > p.to) continue;
        try w.print("<div class=\"zxe-problem zxe-is-{t}\"><span>", .{p.severity});
        try html.escape(w, p.message);
        try w.writeAll("</span>");
        if (p.source.len > 0) {
            try w.writeAll("<small>");
            try html.escape(w, p.source);
            try w.writeAll("</small>");
        }
        try w.writeAll("</div>");
        if (span == null or p.to - p.from < span.?.to - span.?.from) span = .{ .from = p.from, .to = p.to };
    }
    return span;
}

pub fn showProblems(self: *Tip, pos: u32) void {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const span = (self.writeProblems(&aw.writer, pos) catch return) orelse return;
    self.show(aw.written(), span);
}

pub fn giveHover(self: *Tip, t: features.Ticket, text: []const u8, span: ?features.Span) void {
    const v = self.view;
    if (!v.isCurrent(t) or self.hover_ticket == null or self.hover_ticket.?.serial != t.serial) return;
    self.hover_ticket = null;
    if (std.mem.trim(u8, text, " \r\n").len == 0) return;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    _ = self.writeProblems(&aw.writer, self.hover_pos) catch return;
    markdown.write(&aw.writer, text) catch return;
    const m = &v.buffer.?.model;
    const about_span: features.Span = span orelse if (m.wordAt(self.hover_pos)) |r| .{ .from = r.from(), .to = r.to() } else .{ .from = self.hover_pos, .to = self.hover_pos };
    self.show(aw.written(), about_span);
}

pub fn giveMessage(self: *Tip, text: []const u8) void {
    const b = self.view.buffer orelse return;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    aw.writer.writeAll("<p>") catch return;
    html.escape(&aw.writer, text) catch return;
    aw.writer.writeAll("</p>") catch return;
    const head = b.model.primary().head;
    self.show(aw.written(), .{ .from = head, .to = head });
    self.close_timer.start(self, 3000);
}

fn show(self: *Tip, text: []const u8, span: features.Span) void {
    self.closeHover();
    const v = self.view;
    v.settle();
    const el = v.root.add("div", "zxe-popup zxe-tip");
    el.attr("role", "tooltip");
    el.html(text);
    self.hover = el;
    self.span = span;
    self.hover_listeners.on(el, "pointerenter", self, onEnter, .{});
    self.hover_listeners.on(el, "pointerleave", self, onLeave, .{});
    self.hover_listeners.on(el, "click", self, onClick, .{});
    popup.place(el, v.placeOf(span.from), .above);
}

fn onEnter(self: *Tip, _: dom.Event) void {
    self.close_timer.stop();
    self.show_timer.stop();
}

fn onLeave(self: *Tip, _: dom.Event) void {
    self.close_timer.start(self, 300);
}

fn onClick(self: *Tip, e: dom.Event) void {
    const target = e.target() orelse return;
    defer target.deinit();
    const url = target.closestAttr(gpa, "href") orelse return;
    defer gpa.free(url);
    e.prevent();
    const v = self.view;
    if (v.options.openLink) |f| {
        self.closeHover();
        return f(v.options.ctx, v, url);
    }
    if (std.mem.startsWith(u8, url, "http")) dom.window().call("open", .{ url, "_blank", "noopener,noreferrer" });
}

// --- Signatures --- //

pub fn askSignature(self: *Tip, trigger: ?[]const u8) bool {
    const v = self.view;
    const p = v.provides(.signature) orelse return false;
    const f = p.signature orelse return false;
    self.signature_ticket = v.ticket();
    f(p.ctx, v, self.signature_ticket.?, v.buffer.?.model.primary().head, trigger);
    return true;
}

pub fn typed(self: *Tip, text: []const u8) void {
    const v = self.view;
    self.closeHover();
    if (v.provides(.signature)) |p| if (p.triggers) |f| for (f(p.ctx, v.buffer.?, .signature)) |c| if (std.mem.eql(u8, c, text)) {
        _ = self.askSignature(text);
        return;
    };
    if (self.signature != null) _ = self.askSignature(null);
}

pub fn cursorMoved(self: *Tip) void {
    self.closeHover();
    if (self.signature != null) _ = self.askSignature(null);
}

// Null when the cursor isn't in a call.
pub fn giveSignature(self: *Tip, t: features.Ticket, given: ?features.Signature) void {
    const v = self.view;
    if (!v.isCurrent(t) or self.signature_ticket == null or self.signature_ticket.?.serial != t.serial) return;
    const s = given orelse return self.closeSignature();
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    writeSignature(&aw.writer, s) catch return;
    if (self.signature == null) {
        const el = v.root.add("div", "zxe-popup zxe-tip zxe-signature");
        el.attr("role", "tooltip");
        self.signature = el;
    }
    self.signature.?.html(aw.written());
    v.settle();
    popup.place(self.signature.?, v.placeOf(v.buffer.?.model.primary().head), .above);
}

fn writeSignature(w: *std.Io.Writer, s: features.Signature) !void {
    try w.writeAll("<pre><code>");
    if (s.active) |a| if (a.from <= a.to and a.to <= s.label.len) {
        try html.escape(w, s.label[0..a.from]);
        try w.writeAll("<b>");
        try html.escape(w, s.label[a.from..a.to]);
        try w.writeAll("</b>");
        try html.escape(w, s.label[a.to..]);
    } else try html.escape(w, s.label) else try html.escape(w, s.label);
    try w.writeAll("</code></pre>");
    if (s.documentation.len > 0) try markdown.write(w, s.documentation);
}
