// Presentation-only canvas scenes, drawn with the home page's canvas kit.
const std = @import("std");
const k = @import("../home/canvas.zig");

const C = k.C;
const fmt = k.fmt;
const withAlpha = k.withAlpha;

pub const scenes = [_]k.Scene{
    .{ .id = "why-stack", .w = 900, .h = 370, .draw = drawWhyStack },
    .{ .id = "wasm-future", .w = 900, .h = 270, .accent = k.CYAN, .draw = drawWasmFuture },
    .{ .id = "valid-html", .w = 900, .h = 390, .accent = k.CYAN, .draw = drawValidHtml },
};

fn f(i: usize) f64 {
    return @floatFromInt(i);
}

// --- One language across the stack ---

const NEUTRAL = "#a3a3a3";

const Lane = struct {
    title: []const u8,
    color: []const u8,
    to_browser: bool,
    browser_from: []const u8,
    server_from: []const u8,
    token: []const u8,
    token_after: []const u8,
    traits: [3][]const u8,
    caption: []const u8,
};

const lanes = [_]Lane{
    .{
        .title = "The usual fix: JavaScript moves to the server",
        .color = NEUTRAL,
        .to_browser = false,
        .browser_from = "JS",
        .server_from = "Java · Go · PHP",
        .token = "JS",
        .token_after = "JS",
        .traits = .{ "a runtime and GC per request", "types erased at runtime", "slow cold starts" },
        .caption = "One language, with the browser's runtime on the server.",
    },
    .{
        .title = "Ziex: Zig moves to the browser",
        .color = k.GREEN,
        .to_browser = true,
        .browser_from = "JS",
        .server_from = "Zig",
        .token = "Zig",
        .token_after = ".wasm",
        .traits = .{ "statically typed end to end", "compiled ahead of time", "same code on server and client" },
        .caption = "One language, compiled for both sides.",
    },
};

fn drawWhyStack(c: C, t: f64) void {
    const BEAT: f64 = 5.0;
    const active = k.beatIndex(t, BEAT, lanes.len);
    const local = @rem(t, BEAT);
    for (lanes, 0..) |lane, i| {
        const l: f64 = if (i == active) local else if (i < active) BEAT else 0;
        drawLane(c, lane, 10 + f(i) * 200, l, i != active);
    }
    c.setGlobalAlpha(1);
}

fn drawLane(c: C, lane: Lane, y: f64, local: f64, dim: bool) void {
    const W: f64 = 900;
    const pw: f64 = 260;
    const ph: f64 = 132;
    const base: f64 = if (dim) 0.45 else 1;
    c.setGlobalAlpha(base);

    k.text(c, lane.title, 0, y, .{ .font = "500 13px " ++ k.SANS, .color = k.TEXT });
    const py = y + 14;
    const bx: f64 = 0;
    const sx = W - pw;

    const travel = k.easeInOut(k.progress(local, 0.6, 1.5));
    const arrived = local > 2.1;
    const swap = k.easeOut(k.progress(local, 2.1, 0.4));
    const dest_stroke = if (arrived) withAlpha(lane.color, 0.5) else k.LINE;

    k.windowChrome(c, bx, py, pw, ph, "browser", .{ .stroke = if (lane.to_browser) dest_stroke else k.LINE });
    k.panel(c, sx, py, pw, ph, .{ .stroke = if (!lane.to_browser) dest_stroke else k.LINE });
    k.text(c, "server", sx + 14, py + 18, .{ .font = "11px " ++ k.MONO, .color = k.FAINT });

    // Chips: the destination swaps its old language for the arriving one.
    const chip_y = py + 36;
    const dest_x = if (lane.to_browser) bx else sx;
    const src_x = if (lane.to_browser) sx else bx;
    const old = if (lane.to_browser) lane.browser_from else lane.server_from;
    const new = if (lane.to_browser) lane.token_after else lane.token;
    const src_label = if (lane.to_browser) lane.server_from else lane.browser_from;
    chip(c, src_label, src_x + pw / 2, chip_y, lane.color, base);

    if (swap < 1) {
        chip(c, old, dest_x + pw / 2, chip_y, NEUTRAL, base * (1 - swap) * 0.7);
        if (arrived) {
            c.setGlobalAlpha(base * (1 - swap));
            c.setFont("600 12px " ++ k.MONO);
            const ow = k.measure(c, old) / 2 + 8;
            k.line(c, .{ .x = dest_x + pw / 2 - ow, .y = chip_y + 12 }, .{ .x = dest_x + pw / 2 + ow, .y = chip_y + 12 }, NEUTRAL, .{});
        }
    }
    if (swap > 0) chip(c, new, dest_x + pw / 2, chip_y, lane.color, base * swap);
    c.setGlobalAlpha(base);

    for (lane.traits, 0..) |trait, i| {
        const a = k.easeOut(k.progress(local, 2.6 + f(i) * 0.4, 0.4));
        if (a <= 0) continue;
        c.setGlobalAlpha(base * a);
        k.text(c, trait, dest_x + 18, py + 84 + f(i) * 17, .{ .font = "12px " ++ k.SANS, .color = k.MUTED });
    }
    c.setGlobalAlpha(base);

    // Wire, with the compile step in the middle for Zig.
    const wy = py + ph / 2;
    const from_x = if (lane.to_browser) sx else bx + pw;
    const to_x = if (lane.to_browser) bx + pw else sx;
    k.line(c, .{ .x = bx + pw, .y = wy }, .{ .x = sx, .y = wy }, k.LINE, .{});
    if (lane.to_browser) {
        k.line(c, .{ .x = W / 2, .y = wy - 6 }, .{ .x = W / 2, .y = wy + 6 }, k.FAINT, .{});
        k.text(c, "zig build", W / 2, wy - 14, .{ .font = "11px " ++ k.MONO, .color = k.FAINT, .alignment = .center });
    }
    if (travel > 0 and travel < 1) {
        const x = from_x + (to_x - from_x) * travel;
        const label = if (lane.to_browser and travel > 0.5) lane.token_after else lane.token;
        c.save();
        c.setFillStyle("#0a0a0a");
        c.fillRect(x - 28, wy - 10, 56, 20);
        c.restore();
        _ = k.pill(c, label, x, wy - 10, lane.color, .{ .center = true, .h = 20, .font = "600 11px " ++ k.MONO });
    }

    const ca = k.easeOut(k.progress(local, 3.8, 0.5));
    if (ca > 0) {
        c.setGlobalAlpha(base * ca);
        k.text(c, lane.caption, W / 2, wy + 32, .{ .font = "13px " ++ k.SANS, .color = k.TEXT, .alignment = .center });
    }
    c.setGlobalAlpha(1);
}

fn chip(c: C, label: []const u8, cx: f64, y: f64, color: []const u8, alpha: f64) void {
    c.save();
    c.setGlobalAlpha(alpha);
    _ = k.pill(c, label, cx, y, color, .{ .center = true, .h = 24, .pad_x = 12, .font = "600 12px " ++ k.MONO });
    c.restore();
}

// --- WebAssembly keeps getting better ---

const WasmFeature = struct { name: []const u8, shipped: bool };

const wasm_features = [_]WasmFeature{
    .{ .name = "MVP", .shipped = true },
    .{ .name = "Bulk memory", .shipped = true },
    .{ .name = "Multi-value", .shipped = true },
    .{ .name = "Reference types", .shipped = true },
    .{ .name = "SIMD", .shipped = true },
    .{ .name = "Tail calls", .shipped = true },
    .{ .name = "GC", .shipped = true },
    .{ .name = "Exceptions", .shipped = true },
    .{ .name = "JS String Builtins", .shipped = true },
    .{ .name = "Memory64", .shipped = true },
    .{ .name = "JSPI", .shipped = true },
    .{ .name = "ESM integration", .shipped = false },
    .{ .name = "Stack switching", .shipped = false },
    .{ .name = "Shared threads", .shipped = false },
    .{ .name = "Component model", .shipped = false },
};

fn drawWasmFuture(c: C, t: f64) void {
    const W: f64 = 900;
    const LOOP: f64 = 9.5;
    const local = @rem(t, LOOP);
    const x0: f64 = 40;
    const step = (W - x0 * 2) / f(wasm_features.len - 1);
    const ty: f64 = 140;
    const head = x0 + (W - x0 * 2) * k.easeInOut(k.progress(local, 0.3, 6.5));
    const fade = 1 - k.progress(local, LOOP - 0.6, 0.6);
    c.setGlobalAlpha(fade);

    var last_shipped: f64 = x0;
    for (wasm_features, 0..) |w, i| {
        if (w.shipped) last_shipped = x0 + f(i) * step;
    }

    // Track.
    k.line(c, .{ .x = x0, .y = ty }, .{ .x = W - x0, .y = ty }, k.LINE, .{ .width = 2 });
    k.line(c, .{ .x = x0, .y = ty }, .{ .x = @min(head, last_shipped), .y = ty }, k.GREEN, .{ .width = 2 });
    if (head > last_shipped) k.line(c, .{ .x = last_shipped, .y = ty }, .{ .x = head, .y = ty }, k.CYAN, .{ .width = 2, .dash = &[_]f64{ 5, 5 }, .offset = -local * 16 });

    var shown: usize = 0;
    for (wasm_features, 0..) |w, i| {
        const x = x0 + f(i) * step;
        const on = head >= x - 1;
        const color = if (w.shipped) k.GREEN else k.CYAN;
        const above = i % 2 == 0;
        const ly: f64 = if (above) ty - 34 else ty + 44;
        k.line(c, .{ .x = x, .y = ty + (if (above) @as(f64, -8) else 8) }, .{ .x = x, .y = ly + (if (above) @as(f64, 6) else -14) }, if (on) withAlpha(color, 0.35) else k.LINE, .{});
        if (on) {
            if (w.shipped) shown += 1;
            const pop = k.easeOut(k.clamp((head - x) / 40));
            if (w.shipped) {
                dot(c, x, ty, k.GREEN, 3 + 1.5 * pop);
            } else {
                const pulse = 0.5 + 0.5 * @sin(local * 4 + f(i));
                c.setStrokeStyle(withAlpha(k.CYAN, 0.5 + 0.5 * pulse));
                c.setLineWidth(1.5);
                c.beginPath();
                c.arc(x, ty, 5, 0, k.pi * 2, null);
                c.stroke();
            }
        } else {
            c.setFillStyle(k.FAINT);
            c.beginPath();
            c.arc(x, ty, 2.5, 0, k.pi * 2, null);
            c.fill(null);
        }
        k.text(c, w.name, x, ly, .{ .font = if (on) "600 11px " ++ k.SANS else "11px " ++ k.SANS, .color = if (on) (if (w.shipped) k.TEXT else k.CYAN) else k.FAINT, .alignment = .center });
    }

    // Legend and tally.
    dot(c, 6, 14, k.GREEN, 3);
    k.text(c, "standardized", 18, 18, .{ .font = "11px " ++ k.SANS, .color = k.MUTED });
    c.setStrokeStyle(k.CYAN);
    c.setLineWidth(1.5);
    c.beginPath();
    c.arc(112, 14, 4, 0, k.pi * 2, null);
    c.stroke();
    k.text(c, "on the way", 122, 18, .{ .font = "11px " ++ k.SANS, .color = k.MUTED });
    k.text(c, fmt("{d} additions since the MVP", .{if (shown > 0) shown - 1 else 0}), W, 18, .{ .font = "600 12px " ++ k.MONO, .color = k.GREEN, .alignment = .right });

    const ca = k.easeOut(k.progress(local, 6.6, 0.6));
    c.setGlobalAlpha(fade * ca);
    k.text(c, "each one means less JS glue and less JS ↔ Wasm call overhead", W / 2, 250, .{ .font = "13px " ++ k.SANS, .color = k.TEXT, .alignment = .center });
    c.setGlobalAlpha(1);
}

fn dot(c: C, x: f64, y: f64, color: []const u8, r: f64) void {
    c.setFillStyle(color);
    c.beginPath();
    c.arc(x, y, r, 0, k.pi * 2, null);
    c.fill(null);
}

// --- Valid HTML is valid ZX ---

const html_lines = [_][]const u8{
    "<main class=\"page\">",
    "  <h1>Hello, Ziex</h1>",
    "  <p>Just HTML.</p>",
    "  <br>",
    "</main>",
};
// The same lines once inside the component.
const zx_lines = [_][]const u8{
    "<main @{allocator} class=\"page\">",
    "  <h1>Hello, Ziex</h1>",
    "  <p>Just HTML.</p>",
    "  <br />",
    "</main>",
};
const import_line = "const Card = @import(\"card.zx\").Card;";

fn drawValidHtml(c: C, t: f64) void {
    const BEAT0: f64 = 6.0;
    const LOOP: f64 = 11.0;
    const lt = @rem(t, LOOP);
    const second = lt >= BEAT0;
    const l0: f64 = if (second) 99 else lt;
    const l1: f64 = if (second) lt - BEAT0 else 0;
    const fade = 1 - k.progress(lt, LOOP - 0.5, 0.5);
    c.setGlobalAlpha(fade);

    const LH: f64 = 21;
    const lx: f64 = 0;
    const lw: f64 = 300;
    const rx: f64 = 350;
    const rw: f64 = 550;
    const wy: f64 = 16;
    const wh: f64 = 290;
    const row0 = wy + 56;

    k.windowChrome(c, lx, wy, lw, wh, "index.html", .{});
    k.windowChrome(c, rx, wy, rw, wh, "page.zx", .{ .stroke = if (l0 > 3) withAlpha(k.CYAN, 0.45) else k.LINE });

    c.setFont("12px " ++ k.MONO);
    const indent = k.measure(c, "    ");

    // Zig frame around the markup.
    const frame_a = k.easeOut(k.progress(l0, 0.2, 0.6));
    c.setGlobalAlpha(fade * frame_a);
    _ = k.codeLine(c, "pub fn Page(allocator: zx.Allocator) zx.Component {", rx + 16, row0 + LH * 2, .{ .size = 12 });
    _ = k.codeLine(c, "    return (", rx + 16, row0 + LH * 3, .{ .size = 12 });
    _ = k.codeLine(c, "    );", rx + 16, row0 + LH * 9, .{ .size = 12 });
    _ = k.codeLine(c, "}", rx + 16, row0 + LH * 10, .{ .size = 12 });
    c.setGlobalAlpha(fade);

    // Each HTML line flies into the component.
    for (html_lines, zx_lines, 0..) |src, dst, i| {
        const fi = f(i);
        const p = k.easeInOut(k.progress(l0, 0.9 + fi * 0.3, 0.8));
        const from_x = lx + 16;
        const from_y = row0 + fi * LH;
        const to_x = rx + 16 + indent * 2;
        const to_y = row0 + LH * (4 + fi);
        _ = k.codeLine(c, src, from_x, from_y, .{ .size = 12, .dim = p > 0 });
        if (p <= 0) continue;
        const settled = l0 > 3.2;
        const label = if (settled) dst else src;
        _ = k.codeLine(c, label, from_x + (to_x - from_x) * p, from_y + (to_y - from_y) * p, .{ .size = 12 });
        if (settled and !std.mem.eql(u8, src, dst)) {
            const ha = k.easeOut(k.progress(l0, 3.2, 0.4)) * (1 - k.easeOut(k.progress(l1, 0.2, 0.6)));
            c.setGlobalAlpha(fade * ha);
            k.rr(c, to_x - 6, to_y - 15, k.measure(c, dst) + 12, 20, 4);
            c.setStrokeStyle(k.AMBER);
            c.setLineWidth(1);
            c.stroke();
            c.setGlobalAlpha(fade);
        }
    }

    // Beat 1: the only non-Zig line, and what is Zig vs markup.
    if (second) {
        const n = @min(import_line.len, k.floorUsize(l1 / 1.2 * f(import_line.len)));
        _ = k.codeLine(c, import_line[0..n], rx + 16, row0, .{ .size = 12 });
        const ia = k.easeOut(k.progress(l1, 1.3, 0.4));
        c.setGlobalAlpha(fade * ia);
        k.rr(c, rx + 8, row0 - 15, rw - 16, 21, 4);
        c.setFillStyle(withAlpha(k.AMBER, 0.08));
        c.fill(null);
        c.setStrokeStyle(withAlpha(k.AMBER, 0.6));
        c.stroke();
        k.text(c, "the one addition: importing .zx", rx + rw - 16, row0 - 22, .{ .font = "600 10px " ++ k.MONO, .color = k.AMBER, .alignment = .right });

        const ba = k.easeOut(k.progress(l1, 2.0, 0.5));
        c.setGlobalAlpha(fade * ba);
        bracket(c, rx + rw - 14, row0 + LH * 2 - 14, row0 + LH * 3 + 4, k.GREEN, "Zig");
        bracket(c, rx + rw - 14, row0 + LH * 4 - 14, row0 + LH * 8 + 4, k.CYAN, "ZX");
        bracket(c, rx + rw - 14, row0 + LH * 9 - 14, row0 + LH * 10 + 4, k.GREEN, "Zig");
        c.setGlobalAlpha(fade);
    }

    // Notes under the windows.
    const ny = wy + wh + 28;
    if (!second) {
        const notes = [_]struct { s: []const u8, color: []const u8 }{
            .{ .s = "markup copied as-is", .color = k.GREEN },
            .{ .s = "close void tags: <br />", .color = k.AMBER },
            .{ .s = "@{allocator}: optional if static", .color = k.AMBER },
        };
        var x: f64 = lx;
        for (notes, 0..) |note, i| {
            const a = k.easeOut(k.progress(l0, 3.6 + f(i) * 0.4, 0.4));
            c.setGlobalAlpha(fade * a);
            x += k.pill(c, note.s, x, ny - 14, note.color, .{ .h = 22, .pad_x = 10, .font = "600 11px " ++ k.MONO }) + 10;
        }
    } else {
        const a = k.easeOut(k.progress(l1, 2.8, 0.5));
        c.setGlobalAlpha(fade * a);
        k.text(c, "outside markup, a .zx file is plain Zig", rx + rw / 2, ny, .{ .font = "13px " ++ k.SANS, .color = k.TEXT, .alignment = .center });
    }
    c.setGlobalAlpha(1);
}

fn bracket(c: C, x: f64, y0: f64, y1: f64, color: []const u8, label: []const u8) void {
    c.setStrokeStyle(color);
    c.setLineWidth(1.5);
    c.beginPath();
    c.moveTo(x - 6, y0);
    c.lineTo(x, y0);
    c.lineTo(x, y1);
    c.lineTo(x - 6, y1);
    c.stroke();
    k.text(c, label, x - 10, (y0 + y1) / 2 + 4, .{ .font = "600 10px " ++ k.MONO, .color = color, .alignment = .right });
}
