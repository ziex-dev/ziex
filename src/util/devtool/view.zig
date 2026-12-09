// The dev overlay's markup, built as a `zx.Component` tree from its state.
const std = @import("std");
const zx = @import("../../root.zig");
const Overlay = @import("Overlay.zig");
const trace = @import("trace.zig");

const Allocator = std.mem.Allocator;
const Component = zx.Component;
const State = Overlay.State;
const Step = Overlay.Step;

pub const css = @embedFile("overlay.css");

// What a `data-zx` click asks the overlay to do.
pub const Action = enum { toggle, menu, build, errors, trace, close, open, retry, hide };

pub fn root(a: Allocator, st: *const State, now_ms: i64) Component {
    const ui: Ui = .{ .a = a };
    if (st.hidden) return if (st.view == .errors) errors(ui, st) else .none;
    const panel: Component = switch (st.view) {
        .closed => .none,
        .menu => menu(ui, st),
        .build => build(ui, st, now_ms),
        .errors => errors(ui, st),
        .trace => traceSheet(ui, st),
    };
    return ui.frag(.{ panel, badge(ui, st, now_ms) });
}

pub const leave_ms = 300;

pub fn showMs(ok: bool) i64 {
    return if (ok) 1200 else 500;
}

fn badge(ui: Ui, st: *const State, now_ms: i64) Component {
    const indicator: Component = if (st.view != .closed) .none else switch (st.status) {
        .building => if (st.build_total > 0)
            dial(ui, "blue", @as(f64, @floatFromInt(st.build_completed)) / @as(f64, @floatFromInt(st.build_total)), ui.raw(icons.build))
        else
            spinner(ui, "blue", icons.build),
        .reconnecting => spinner(ui, "amber", icons.plug),
        .connecting, .connected, .failed => if (st.errors.len > 0)
            dial(ui, "red", 1, ui.el(.span, .{ .class = "num" }, .{ui.fmt("{d}", .{countErrors(st)})}))
        else if (st.finished != null)
            dial(ui, "green", 1, ui.raw(icons.check))
        else
            .none,
    };
    const leaving = if (st.finished) |f| now_ms - f.at >= showMs(f.ok) else false;
    const title = switch (st.status) {
        .building => if (st.build_total > 0) ui.str("Rebuilding {d}/{d}", .{ st.build_completed, st.build_total }) else "Rebuilding",
        .reconnecting => "Reconnecting to the dev server",
        .connecting, .connected, .failed => if (st.errors.len > 0) ui.str("{d} {s}", .{ countErrors(st), plural(countErrors(st), "error") }) else "Ziex dev",
    };
    const extra: Component = switch (indicator) {
        .none => .none,
        else => ui.el(.span, .{ .class = if (leaving) "extra leaving" else "extra" }, .{ ui.el(.span, .{ .class = "divider" }, .{}), indicator }),
    };
    return ui.el(.button, .{ .class = "badge", .action = .toggle, .title = title }, .{ ui.raw(icons.logo), extra });
}

fn spinner(ui: Ui, color: []const u8, glyph: []const u8) Component {
    return ui.el(.span, .{ .class = ui.str("ind {s}", .{color}) }, .{ ui.raw(icons.spinner), ui.raw(glyph) });
}

// A ring filled to `fraction` around `inner`.
fn dial(ui: Ui, color: []const u8, fraction: f64, inner: Component) Component {
    const circumference = 2 * std.math.pi * 8.0;
    const ring = ui.str(
        \\<svg class="dial" viewBox="0 0 20 20"><circle class="track" cx="10" cy="10" r="8"/><circle class="arc" cx="10" cy="10" r="8" transform="rotate(-90 10 10)" stroke-dasharray="{d:.2} {d:.2}"/></svg>
    , .{ circumference * std.math.clamp(fraction, 0, 1), circumference });
    return ui.el(.span, .{ .class = ui.str("ind {s}", .{color}) }, .{ ui.raw(ring), inner });
}

fn countErrors(st: *const State) usize {
    var n: usize = 0;
    for (st.errors) |d| {
        if (d.kind == .@"error") n += 1;
    }
    return @max(n, @min(st.errors.len, 1));
}

fn plural(n: usize, comptime word: []const u8) []const u8 {
    return if (n == 1) word else word ++ "s";
}

fn dot(ui: Ui, color: []const u8) Component {
    return ui.el(.span, .{ .class = ui.str("dot {s}", .{color}) }, .{});
}

fn menu(ui: Ui, st: *const State) Component {
    const trace_row = if (st.trace_id == null)
        ui.el(.div, .{ .class = "row muted" }, .{ ui.el(.span, .{}, .{"Trace"}), ui.el(.span, .{}, .{"Telemetry off"}) })
    else
        ui.el(.button, .{ .class = "row", .action = .trace }, .{
            ui.el(.span, .{}, .{"Trace"}),
            ui.el(.span, .{ .class = "muted" }, .{switch (st.trace) {
                .loaded => |t| ms(ui, t.duration),
                else => ui.txt("View"),
            }}),
        });

    return ui.el(.div, .{ .class = "menu" }, .{
        ui.el(.button, .{ .class = "row", .action = .build }, .{
            ui.el(.span, .{}, .{"Build"}),
            ui.el(.span, .{ .class = "muted" }, .{ buildSummary(ui, st), " \u{203A}" }),
        }),
        if (st.errors.len > 0) errorsRow(ui, st) else .none,
        trace_row,
        ui.el(.div, .{ .class = "foot muted" }, .{
            ui.el(.span, .{}, .{ui.fmt("Ziex {s}", .{zx.info.version})}),
            ui.el(.span, .{ .class = "keys" }, .{
                ui.el(.kbd, .{ .title = "Show or hide" }, .{st.shortcut}),
                ui.el(.button, .{
                    .class = "x",
                    .action = .hide,
                    .title = ui.str("Hide until this tab closes ({s} shows it)", .{st.shortcut}),
                }, .{ui.raw(icons.close)}),
            }),
        }),
    });
}

fn errorsRow(ui: Ui, st: *const State) Component {
    const n = countErrors(st);
    return ui.el(.button, .{ .class = "row", .action = .errors }, .{
        ui.el(.span, .{}, .{"Errors"}),
        ui.el(.span, .{ .class = "muted" }, .{ ui.fmt("{d}", .{n}), " \u{203A}" }),
    });
}

fn buildSummary(ui: Ui, st: *const State) Component {
    return switch (st.status) {
        .building => if (st.build_total > 0) ui.fmt("{d}/{d}", .{ st.build_completed, st.build_total }) else ui.txt("Rebuilding"),
        .reconnecting => ui.txt("Disconnected"),
        .connecting, .connected, .failed => if (st.errors.len > 0) ui.fmt("{d} errors", .{countErrors(st)}) else ui.txt("OK"),
    };
}

fn build(ui: Ui, st: *const State, now_ms: i64) Component {
    const elapsed: Component = switch (st.status) {
        .building => duration(ui, now_ms - st.build_started),
        else => if (st.last_build_ms) |t| duration(ui, t) else .none,
    };
    const status: Component = switch (st.status) {
        .building => progress(ui, st),
        .reconnecting => ui.el(.div, .{ .class = "row" }, .{ui.el(.span, .{}, .{ dot(ui, "amber"), " Dev server disconnected" })}),
        .connecting, .connected, .failed => if (st.errors.len > 0) blk: {
            const n = countErrors(st);
            break :blk ui.el(.button, .{ .class = "row", .action = .errors }, .{
                ui.el(.span, .{}, .{ dot(ui, "red"), ui.fmt(" Failed, {d} {s}", .{ n, plural(n, "error") }) }),
                ui.el(.span, .{ .class = "muted" }, .{"View \u{203A}"}),
            });
        } else ui.el(.div, .{ .class = "row" }, .{ui.el(.span, .{}, .{ dot(ui, "green"), " Up to date" })}),
    };
    return ui.el(.div, .{ .class = "menu wide" }, .{
        ui.el(.div, .{ .class = "title" }, .{
            ui.el(.button, .{ .class = "back", .action = .menu, .title = "Back" }, .{"\u{2039}"}),
            ui.el(.span, .{}, .{"Build"}),
            ui.el(.span, .{ .class = "muted grow" }, .{elapsed}),
        }),
        status,
        steps(ui, st),
    });
}

fn progress(ui: Ui, st: *const State) Component {
    const pct = if (st.build_total > 0) @as(f64, @floatFromInt(st.build_completed)) * 100 / @as(f64, @floatFromInt(st.build_total)) else 0;
    const step = if (st.build_step_len > 0) st.buildStep() else "Rebuilding";
    return ui.frag(.{
        ui.el(.div, .{ .class = "row" }, .{
            ui.el(.span, .{ .class = "step" }, .{ ui.raw(icons.spinner), " ", step }),
            ui.el(.span, .{ .class = "muted" }, .{ui.fmt("{d}/{d}", .{ st.build_completed, st.build_total })}),
        }),
        ui.el(.div, .{ .class = "progress" }, .{ui.el(.div, .{ .style = ui.str("width:{d:.1}%", .{pct}) }, .{})}),
        phaseRow(ui, st),
    });
}

// What the step is doing, e.g. `Semantic Analysis 6864`.
fn phaseRow(ui: Ui, st: *const State) Component {
    if (st.build_phase_len == 0) return .none;
    const counts: Component = if (st.build_phase_total > 0)
        ui.fmt("{d}/{d}", .{ st.build_phase_completed, st.build_phase_total })
    else if (st.build_phase_completed > 0)
        ui.fmt("{d}", .{st.build_phase_completed})
    else
        .none;
    return ui.el(.div, .{ .class = "row" }, .{
        ui.el(.span, .{ .class = "muted" }, .{st.buildPhase()}),
        ui.el(.span, .{ .class = "muted" }, .{counts}),
    });
}

// Newest first while building; after, slowest first, grouped by kind once that helps.
fn steps(ui: Ui, st: *const State) Component {
    const all = st.steps.items;
    if (all.len == 0) return .none;
    var failed: usize = 0;
    for (all) |step| {
        if (step.status == .failure) failed += 1;
    }
    const head = ui.el(.div, .{ .class = "steps-head muted" }, .{ui.el(.span, .{}, .{
        ui.fmt("{d} steps ran", .{all.len}),
        if (failed > 0) ui.frag(.{ ", ", ui.el(.span, .{ .class = "red" }, .{ui.fmt("{d} failed", .{failed})}) }) else .none,
    })});

    const order = ui.a.alloc(*const Step, all.len) catch return .none;
    for (all, order) |*step, *o| o.* = step;
    var rows: std.ArrayList(Component) = .empty;
    if (st.status == .building) {
        std.mem.reverse(*const Step, order);
        for (order) |step| rows.append(ui.a, stepRow(ui, step, step.name)) catch {};
        return ui.frag(.{ head, ui.el(.div, .{ .class = "steps" }, .{rows.items}) });
    }
    std.mem.sort(*const Step, order, {}, slower);

    var groups: [16]Group = undefined;
    const g = groupSteps(order, &groups);
    if (order.len < 6 or g < 2 or g == order.len or g > groups.len) {
        for (order) |step| rows.append(ui.a, stepRow(ui, step, step.name)) catch {};
    } else for (groups[0..g]) |group| {
        rows.append(ui.a, ui.el(.div, .{ .class = "group" }, .{
            ui.el(.span, .{}, .{group.kind}),
            ui.el(.span, .{ .class = "muted" }, .{
                ui.fmt("{d}", .{group.count}),
                if (group.failed > 0) ui.frag(.{ " \u{00B7} ", ui.el(.span, .{ .class = "red" }, .{ui.fmt("{d} failed", .{group.failed})}) }) else .none,
            }),
        })) catch {};
        for (order) |step| {
            if (!std.mem.eql(u8, stepKind(step.name), group.kind)) continue;
            const rest = std.mem.trimStart(u8, step.name[group.kind.len..], " ");
            rows.append(ui.a, stepRow(ui, step, if (rest.len > 0) rest else step.name)) catch {};
        }
    }
    return ui.frag(.{ head, ui.el(.div, .{ .class = "steps" }, .{rows.items}) });
}

fn slower(_: void, x: *const Step, y: *const Step) bool {
    return x.ms > y.ms;
}

const Group = struct { kind: []const u8, count: usize = 0, failed: usize = 0 };

// Groups in first-seen order; more than `out.len` when they don't fit.
fn groupSteps(order: []const *const Step, out: []Group) usize {
    var n: usize = 0;
    for (order) |step| {
        const kind = stepKind(step.name);
        const group = for (out[0..n]) |*existing| {
            if (std.mem.eql(u8, existing.kind, kind)) break existing;
        } else blk: {
            if (n == out.len) return out.len + 1;
            out[n] = .{ .kind = kind };
            n += 1;
            break :blk &out[n - 1];
        };
        group.count += 1;
        if (step.status == .failure) group.failed += 1;
    }
    return n;
}

// `compile exe app Debug native` is a `compile`.
fn stepKind(name: []const u8) []const u8 {
    return name[0 .. std.mem.findScalar(u8, name, ' ') orelse name.len];
}

fn stepRow(ui: Ui, step: *const Step, label: []const u8) Component {
    const class, const time = switch (step.status) {
        .success => .{ "name", duration(ui, @intCast(step.ms)) },
        .failure => .{ "name red", duration(ui, @intCast(step.ms)) },
        .skipped => .{ "name muted", ui.txt("skipped") },
    };
    return ui.el(.div, .{ .class = "steprow" }, .{
        ui.el(.span, .{ .class = class, .title = step.name }, .{label}),
        ui.el(.span, .{ .class = "muted" }, .{time}),
    });
}

fn errors(ui: Ui, st: *const State) Component {
    if (st.errors.len == 0) return .none;
    const n = countErrors(st);
    var cards: std.ArrayList(Component) = .empty;
    for (st.errors) |d| {
        const color = switch (d.kind) {
            .@"error" => "red",
            .warning => "amber",
            .note => "muted",
        };
        const location: Component = if (d.file.len == 0) .none else ui.frag(.{
            ui.el(.a, .{ .class = "file", .action = .open, .arg = ui.str("{s}:{d}:{d}", .{ d.file, d.line, d.col }) }, .{
                d.file,
                if (d.line > 0) ui.fmt(":{d}", .{d.line}) else .none,
                if (d.col > 0) ui.fmt(":{d}", .{d.col}) else .none,
            }),
            " ",
            ui.el(.span, .{ .class = ui.str("kind {s}", .{color}) }, .{@tagName(d.kind)}),
        });
        const source: Component = if (d.source_html) |html|
            ui.el(.pre, .{ .class = "code zx-dev-code" }, .{ui.raw(html)})
        else if (d.source) |src|
            ui.el(.pre, .{ .class = "code" }, .{src})
        else
            .none;
        cards.append(ui.a, ui.el(.div, .{ .class = "card" }, .{
            location,
            ui.el(.div, .{ .class = ui.str("msg {s}", .{color}) }, .{d.message}),
            source,
        })) catch {};
    }
    return ui.el(.div, .{ .class = "menu panel" }, .{
        ui.el(.div, .{ .class = "title" }, .{
            ui.el(.button, .{ .class = "back", .action = .menu, .title = "Back" }, .{"\u{2039}"}),
            ui.el(.span, .{}, .{"Errors"}),
            ui.el(.span, .{ .class = "muted grow" }, .{ui.fmt("{d} {s}", .{ n, plural(n, "error") })}),
            ui.el(.button, .{ .class = "x", .action = .close, .title = "Dismiss" }, .{ui.raw(icons.close)}),
        }),
        ui.el(.div, .{ .class = "cards" }, .{cards.items}),
    });
}

fn traceSheet(ui: Ui, st: *const State) Component {
    const head: Component = switch (st.trace) {
        .none, .loading => ui.el(.span, .{ .class = "muted" }, .{"Loading trace"}),
        .missing => ui.frag(.{
            ui.el(.span, .{ .class = "muted" }, .{"No spans recorded for this request yet"}),
            ui.el(.button, .{ .class = "ghost", .action = .retry }, .{"Retry"}),
        }),
        .loaded => |t| ui.frag(.{
            ui.el(.strong, .{}, .{t.name()}),
            ui.el(.span, .{ .class = "muted" }, .{ ms(ui, t.duration), ui.fmt(" \u{00B7} {d} spans", .{t.spans.len}) }),
            ui.el(.button, .{ .class = "ghost", .action = .retry }, .{"Refresh"}),
        }),
    };
    const body: Component = switch (st.trace) {
        .loaded => |t| blk: {
            var rows: std.ArrayList(Component) = .empty;
            for (t.spans) |span| rows.append(ui.a, spanRow(ui, t, span)) catch {};
            break :blk ui.el(.div, .{ .class = "scroll" }, .{rows.items});
        },
        else => .none,
    };
    return ui.el(.div, .{ .class = "sheet trace" }, .{
        ui.el(.div, .{ .class = "head" }, .{ head, ui.el(.button, .{ .class = "ghost", .action = .close }, .{"Close"}) }),
        body,
    });
}

fn spanRow(ui: Ui, t: trace.Trace, span: trace.Span) Component {
    const bar = t.bar(span);
    const detail = span.attribute("db.query.text") orelse span.attribute("url.path") orelse span.attribute("peer.service") orelse "";
    return ui.el(.div, .{ .class = "span", .title = spanTitle(ui, span) }, .{
        ui.el(.div, .{ .class = "slabel", .style = ui.str("padding-left:{d}px", .{@as(u32, span.depth) * 12}) }, .{
            span.name,
            " ",
            ui.el(.span, .{ .class = "muted" }, .{detail}),
        }),
        ui.el(.div, .{ .class = "track" }, .{ui.el(.div, .{
            .class = ui.str("bar {s}", .{barColor(span)}),
            .style = ui.str("left:{d:.3}%;width:{d:.3}%", .{ bar.left * 100, @max(bar.width * 100, 0.3) }),
        }, .{})}),
        ui.el(.div, .{ .class = "ms" }, .{ms(ui, span.duration)}),
    });
}

fn spanTitle(ui: Ui, span: trace.Span) []const u8 {
    var w: std.Io.Writer.Allocating = .init(ui.a);
    if (span.err) |e| w.writer.print("error: {s}\n", .{e}) catch {};
    for (span.attributes) |attr| w.writer.print("{s}: {s}\n", .{ attr.key, attr.value }) catch {};
    return w.written();
}

fn barColor(span: trace.Span) []const u8 {
    if (span.err != null) return "red";
    return switch (span.kind) {
        .server => "blue",
        .client => if (std.mem.startsWith(u8, span.name, "db")) "amber" else "teal",
        else => if (std.mem.startsWith(u8, span.name, "db")) "amber" else "violet",
    };
}

fn ms(ui: Ui, ns: i128) Component {
    const v = @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
    if (v < 1) return ui.fmt("{d:.2}ms", .{v});
    if (v < 100) return ui.fmt("{d:.1}ms", .{v});
    return ui.fmt("{d:.0}ms", .{v});
}

fn duration(ui: Ui, t: i64) Component {
    if (t < 1000) return ui.fmt("{d}ms", .{t});
    return ui.fmt("{d:.1}s", .{@as(f64, @floatFromInt(t)) / 1000});
}

const icons = struct {
    const logo = icon("logo");
    const spinner = icon("spinner");
    const close = icon("close");
    const build = icon("build");
    const plug = icon("plug");
    const check = icon("check");

    fn icon(comptime name: []const u8) []const u8 {
        @setEvalBranchQuota(100_000);
        const html = @embedFile("icons.html");
        const marker = "<!-- " ++ name ++ " -->";
        const start = (std.mem.find(u8, html, marker) orelse @compileError("no icon " ++ name)) + marker.len;
        const end = std.mem.findPos(u8, html, start, "<!--") orelse html.len;
        return std.mem.trim(u8, html[start..end], " \n");
    }
};

// `ui.el(.div, .{ .class = "row" }, .{ "text", child, children })`
const Ui = struct {
    a: Allocator,

    const Props = struct {
        class: ?[]const u8 = null,
        title: ?[]const u8 = null,
        style: ?[]const u8 = null,
        action: ?Action = null,
        arg: ?[]const u8 = null,
    };

    fn el(ui: Ui, tag: zx.Element.Tag, props: Props, children: anytype) Component {
        var attrs: std.ArrayList(zx.Element.Attribute) = .empty;
        const action = if (props.action) |act| @tagName(act) else null;
        inline for (.{ .{ "class", props.class }, .{ "title", props.title }, .{ "style", props.style }, .{ "data-zx", action }, .{ "data-arg", props.arg } }) |pair| {
            if (pair[1]) |v| attrs.append(ui.a, .{ .name = pair[0], .value = v }) catch {};
        }
        return .{ .element = .{ .tag = tag, .attributes = attrs.items, .children = ui.kids(children) } };
    }

    fn frag(ui: Ui, children: anytype) Component {
        return .{ .element = .{ .tag = .fragment, .children = ui.kids(children) } };
    }

    fn kids(ui: Ui, children: anytype) []const Component {
        var out: std.ArrayList(Component) = .empty;
        inline for (children) |child| {
            switch (@TypeOf(child)) {
                Component => out.append(ui.a, child) catch {},
                []Component, []const Component => out.appendSlice(ui.a, child) catch {},
                else => out.append(ui.a, .{ .text = child }) catch {},
            }
        }
        return out.items;
    }

    fn txt(_: Ui, text: []const u8) Component {
        return .{ .text = text };
    }

    fn fmt(ui: Ui, comptime f: []const u8, args: anytype) Component {
        return .{ .text = ui.str(f, args) };
    }

    fn str(ui: Ui, comptime f: []const u8, args: anytype) []const u8 {
        return ui.a.print(f, args) catch "";
    }

    // Trusted markup: icons and the dev server's highlighted source.
    fn raw(ui: Ui, html: []const u8) Component {
        const children = ui.a.dupe(Component, &.{.{ .text = html }}) catch return .none;
        return .{ .element = .{ .tag = .fragment, .children = children, .escaping = .none } };
    }
};
