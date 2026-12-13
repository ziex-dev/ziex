// Presentation-only canvas scenes, drawn with the home page's canvas kit.
const std = @import("std");
const k = @import("../home/canvas.zig");

const C = k.C;
const fmt = k.fmt;
const withAlpha = k.withAlpha;

pub const scenes = [_]k.Scene{
    .{ .id = "why-stack", .w = 900, .h = 400, .hold = 9.9, .draw = drawWhyStack },
    .{ .id = "wasm-future", .w = 900, .h = 270, .accent = k.WASM, .hold = 8.8, .draw = drawWasmFuture },
    .{ .id = "valid-html", .w = 900, .h = 390, .accent = k.ZIG, .hold = 10.4, .draw = drawValidHtml },
};

fn f(i: usize) f64 {
    return @floatFromInt(i);
}

// --- One language and toolchain across the stack ---

const NEUTRAL = "#a3a3a3";
const logos = @import("../home/logos.zig");

// Brand colors and Simple Icons (CC0) paths on a 24×24 grid.
const Lang = struct { name: []const u8, color: []const u8, path: []const u8 };
const L = struct {
    const js: Lang = .{ .name = "JS", .color = "#f7df1e", .path = "M0 0h24v24H0V0zm22.034 18.276c-.175-1.095-.888-2.015-3.003-2.873-.736-.345-1.554-.585-1.797-1.14-.091-.33-.105-.51-.046-.705.15-.646.915-.84 1.515-.66.39.12.75.42.976.9 1.034-.676 1.034-.676 1.755-1.125-.27-.42-.404-.601-.586-.78-.63-.705-1.469-1.065-2.834-1.034l-.705.089c-.676.165-1.32.525-1.71 1.005-1.14 1.291-.811 3.541.569 4.471 1.365 1.02 3.361 1.244 3.616 2.205.24 1.17-.87 1.545-1.966 1.41-.811-.18-1.26-.586-1.755-1.336l-1.83 1.051c.21.48.45.689.81 1.109 1.74 1.756 6.09 1.666 6.871-1.004.029-.09.24-.705.074-1.65l.046.067zm-8.983-7.245h-2.248c0 1.938-.009 3.864-.009 5.805 0 1.232.063 2.363-.138 2.711-.33.689-1.18.601-1.566.48-.396-.196-.597-.466-.83-.855-.063-.105-.11-.196-.127-.196l-1.825 1.125c.305.63.75 1.172 1.324 1.517.855.51 2.004.675 3.207.405.783-.226 1.458-.691 1.811-1.411.51-.93.402-2.07.397-3.346.012-2.054 0-4.109 0-6.179l.004-.056z" };
    const go: Lang = .{ .name = "Go", .color = "#00add8", .path = "M1.811 10.231c-.047 0-.058-.023-.035-.059l.246-.315c.023-.035.081-.058.128-.058h4.172c.046 0 .058.035.035.07l-.199.303c-.023.036-.082.07-.117.07zM.047 11.306c-.047 0-.059-.023-.035-.058l.245-.316c.023-.035.082-.058.129-.058h5.328c.047 0 .07.035.058.07l-.093.28c-.012.047-.058.07-.105.07zm2.828 1.075c-.047 0-.059-.035-.035-.07l.163-.292c.023-.035.07-.07.117-.07h2.337c.047 0 .07.035.07.082l-.023.28c0 .047-.047.082-.082.082zm12.129-2.36c-.736.187-1.239.327-1.963.514-.176.046-.187.058-.34-.117-.174-.199-.303-.327-.548-.444-.737-.362-1.45-.257-2.115.175-.795.514-1.204 1.274-1.192 2.22.011.935.654 1.706 1.577 1.835.795.105 1.46-.175 1.987-.77.105-.13.198-.27.315-.434H10.47c-.245 0-.304-.152-.222-.35.152-.362.432-.97.596-1.274a.315.315 0 01.292-.187h4.253c-.023.316-.023.631-.07.947a4.983 4.983 0 01-.958 2.29c-.841 1.11-1.94 1.8-3.33 1.986-1.145.152-2.209-.07-3.143-.77-.865-.655-1.356-1.52-1.484-2.595-.152-1.274.222-2.419.993-3.424.83-1.086 1.928-1.776 3.272-2.02 1.098-.2 2.15-.07 3.096.571.62.41 1.063.97 1.356 1.648.07.105.023.164-.117.2m3.868 6.461c-1.064-.024-2.034-.328-2.852-1.029a3.665 3.665 0 01-1.262-2.255c-.21-1.32.152-2.489.947-3.529.853-1.122 1.881-1.706 3.272-1.95 1.192-.21 2.314-.095 3.33.595.923.63 1.496 1.484 1.648 2.605.198 1.578-.257 2.863-1.344 3.962-.771.783-1.718 1.273-2.805 1.495-.315.06-.63.07-.934.106zm2.78-4.72c-.011-.153-.011-.27-.034-.387-.21-1.157-1.274-1.81-2.384-1.554-1.087.245-1.788.935-2.045 2.033-.21.912.234 1.835 1.075 2.21.643.28 1.285.244 1.905-.07.923-.48 1.425-1.228 1.484-2.233z" };
    const php: Lang = .{ .name = "PHP", .color = "#777bb4", .path = "M7.01 10.207h-.944l-.515 2.648h.838c.556 0 .97-.105 1.242-.314.272-.21.455-.559.55-1.049.092-.47.05-.802-.124-.995-.175-.193-.523-.29-1.047-.29zM12 5.688C5.373 5.688 0 8.514 0 12s5.373 6.313 12 6.313S24 15.486 24 12c0-3.486-5.373-6.312-12-6.312zm-3.26 7.451c-.261.25-.575.438-.917.551-.336.108-.765.164-1.285.164H5.357l-.327 1.681H3.652l1.23-6.326h2.65c.797 0 1.378.209 1.744.628.366.418.476 1.002.33 1.752a2.836 2.836 0 0 1-.305.847c-.143.255-.33.49-.561.703zm4.024.715l.543-2.799c.063-.318.039-.536-.068-.651-.107-.116-.336-.174-.687-.174H11.46l-.704 3.625H9.388l1.23-6.327h1.367l-.327 1.682h1.218c.767 0 1.295.134 1.586.401s.378.7.263 1.299l-.572 2.944h-1.389zm7.597-2.265a2.782 2.782 0 0 1-.305.847c-.143.255-.33.49-.561.703a2.44 2.44 0 0 1-.917.551c-.336.108-.765.164-1.286.164h-1.18l-.327 1.682h-1.378l1.23-6.326h2.649c.797 0 1.378.209 1.744.628.366.417.477 1.001.331 1.751zM17.766 10.207h-.943l-.516 2.648h.838c.557 0 .971-.105 1.242-.314.272-.21.455-.559.551-1.049.092-.47.049-.802-.125-.995s-.524-.29-1.047-.29z" };
    const python: Lang = .{ .name = "Python", .color = "#3776ab", .path = "M11.858 0c-.978.005-1.913.088-2.736.234C6.7.662 6.26 1.558 6.26 3.21v2.182h5.725v.727H4.111c-1.664 0-3.121 1-3.577 2.903-.526 2.181-.549 3.542 0 5.82.407 1.694 1.379 2.902 3.043 2.902h1.969v-2.616c0-1.89 1.635-3.557 3.576-3.557h5.72c1.591 0 2.862-1.31 2.862-2.91v-5.45c0-1.553-1.309-2.718-2.863-2.977A18 18 0 0 0 11.858 0M8.762 1.755c.591 0 1.074.491 1.074 1.095 0 .601-.483 1.087-1.074 1.087A1.08 1.08 0 0 1 7.688 2.85c0-.604.48-1.095 1.074-1.095m9.656 4.364v2.543c0 1.971-1.671 3.63-3.577 3.63H9.122c-1.566 0-2.862 1.34-2.862 2.91v5.452c0 1.551 1.349 2.464 2.862 2.91 1.813.532 3.55.628 5.72 0 1.44-.418 2.862-1.258 2.862-2.91V18.47h-5.719v-.727h8.582c1.664 0 2.284-1.16 2.862-2.903.598-1.793.573-3.518 0-5.819-.41-1.656-1.196-2.903-2.862-2.903zm-3.216 13.807a1.08 1.08 0 0 1 1.074 1.088c0 .604-.48 1.094-1.074 1.094-.592 0-1.075-.49-1.075-1.094 0-.601.483-1.088 1.075-1.088" };
    const zig: Lang = .{ .name = "Zig", .color = "#f7a41d", .path = "m23.53 1.02-7.686 3.45h-7.06l-2.98 3.452h7.173L.47 22.98l7.681-3.607h7.065v-.002l2.978-3.45-7.148-.001 12.482-14.9zM0 4.47v14.901h1.883l2.98-3.45H3.451v-8h.942l2.824-3.45H0zm22.117 0-2.98 3.608h1.412v7.844h-.942l-2.98 3.45H24V4.47h-1.883z" };
    const wasm: Lang = .{ .name = "Wasm", .color = "#654ff0", .path = "M14.745,0c0,0.042,0,0.085,0,0.129c0,1.52-1.232,2.752-2.752,2.752c-1.52,0-2.752-1.232-2.752-2.752 c0-0.045,0-0.087,0-0.129H0v24h24V0H14.745z M11.454,21.431l-1.169-5.783h-0.02l-1.264,5.783H7.39l-1.824-8.497h1.59l1.088,5.783 h0.02l1.311-5.783h1.487l1.177,5.854h0.02l1.242-5.854h1.561l-2.027,8.497H11.454z M20.209,21.431l-0.542-1.891h-2.861l-0.417,1.891 h-1.59l2.056-8.497h2.509l2.5,8.497H20.209z M17.812,15.028l-0.694,3.118h2.159l-0.796-3.118H17.812z" };
};

const Lane = struct {
    title: []const u8,
    color: []const u8,
    to_browser: bool,
    // Already on the source side, replaced on the destination, then arriving.
    source: []const Lang,
    replaced: []const Lang,
    token: Lang,
    token_after: Lang,
    traits: [3][]const u8,
    caption: []const u8,
};

const lanes = [_]Lane{
    .{
        .title = "Common approach: JavaScript on the server",
        .color = NEUTRAL,
        .to_browser = false,
        .source = &.{L.js},
        .replaced = &.{ L.go, L.php, L.python },
        .token = L.js,
        .token_after = L.js,
        .traits = .{ "a runtime and GC per request", "types erased at runtime", "slow cold starts" },
        .caption = "One language, running the browser's runtime on the server.",
    },
    .{
        .title = "Ziex: Zig in the browser",
        .color = k.ZIG,
        .to_browser = true,
        .source = &.{L.zig},
        .replaced = &.{L.js},
        .token = L.zig,
        .token_after = L.wasm,
        .traits = .{ "statically typed end to end", "compiled ahead of time", "one toolchain for server and client" },
        .caption = "One language and one toolchain for both sides.",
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
    const pw: f64 = 280;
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

    // Chips: the destination swaps its old languages for the arriving one.
    const chip_y = py + 36;
    const dest_x = if (lane.to_browser) bx else sx;
    const src_x = if (lane.to_browser) sx else bx;
    chips(c, lane.source, src_x + pw / 2, chip_y, base, false);
    if (swap < 1) chips(c, lane.replaced, dest_x + pw / 2, chip_y, base * (1 - swap) * 0.8, arrived);
    if (swap > 0) chips(c, &.{lane.token_after}, dest_x + pw / 2, chip_y, base * swap, false);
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
        const tok = if (lane.to_browser and travel > 0.5) lane.token_after else lane.token;
        chips(c, &.{tok}, x, wy - 12, base, false);
    }

    const ca = k.easeOut(k.progress(local, 3.8, 0.5));
    if (ca > 0) {
        c.setGlobalAlpha(base * ca);
        k.text(c, lane.caption, W / 2, py + ph + 24, .{ .font = "13px " ++ k.SANS, .color = k.TEXT, .alignment = .center });
    }
    c.setGlobalAlpha(1);
}

const CHIP_H: f64 = 24;
const CHIP_GAP: f64 = 6;
const CHIP_FONT = "600 12px " ++ k.MONO;

fn chipWidth(c: C, lang: Lang) f64 {
    c.setFont(CHIP_FONT);
    return 10 + 14 + 6 + k.measure(c, lang.name) + 10;
}

// A row of language chips centred on `cx`: logo and name in the language's color.
fn chips(c: C, langs: []const Lang, cx: f64, y: f64, alpha: f64, struck: bool) void {
    if (alpha <= 0) return;
    var total: f64 = 0;
    for (langs) |lang| total += chipWidth(c, lang);
    total += CHIP_GAP * f(langs.len -| 1);
    var x = cx - total / 2;
    c.save();
    c.setGlobalAlpha(alpha);
    for (langs) |lang| {
        const w = chipWidth(c, lang);
        k.rr(c, x, y, w, CHIP_H, CHIP_H / 2);
        c.setFillStyle("#0a0a0a");
        c.fill(null);
        c.setFillStyle(withAlpha(lang.color, 0.12));
        c.fill(null);
        c.setStrokeStyle(withAlpha(lang.color, 0.45));
        c.setLineWidth(1);
        c.stroke();
        logo(c, lang, x + 10, y + 5, 14);
        k.text(c, lang.name, x + 30, y + CHIP_H / 2 + 4, .{ .font = CHIP_FONT, .color = lang.color });
        if (struck) k.line(c, .{ .x = x + 4, .y = y + CHIP_H / 2 }, .{ .x = x + w - 4, .y = y + CHIP_H / 2 }, NEUTRAL, .{});
        x += w + CHIP_GAP;
    }
    c.restore();
}

fn logo(c: C, lang: Lang, x: f64, y: f64, size: f64) void {
    logos.draw(c, lang.path, lang.color, x, y, size);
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
    k.line(c, .{ .x = x0, .y = ty }, .{ .x = @min(head, last_shipped), .y = ty }, k.WASM, .{ .width = 2 });
    if (head > last_shipped) k.line(c, .{ .x = last_shipped, .y = ty }, .{ .x = head, .y = ty }, k.TERM.yellow, .{ .width = 2, .dash = &[_]f64{ 5, 5 }, .offset = -local * 16 });

    var shown: usize = 0;
    for (wasm_features, 0..) |w, i| {
        const x = x0 + f(i) * step;
        const on = head >= x - 1;
        const color = if (w.shipped) k.WASM else k.TERM.yellow;
        const above = i % 2 == 0;
        const ly: f64 = if (above) ty - 34 else ty + 44;
        k.line(c, .{ .x = x, .y = ty + (if (above) @as(f64, -8) else 8) }, .{ .x = x, .y = ly + (if (above) @as(f64, 6) else -14) }, if (on) withAlpha(color, 0.35) else k.LINE, .{});
        if (on) {
            if (w.shipped) shown += 1;
            const pop = k.easeOut(k.clamp((head - x) / 40));
            if (w.shipped) {
                dot(c, x, ty, k.WASM, 3 + 1.5 * pop);
            } else {
                const pulse = 0.5 + 0.5 * @sin(local * 4 + f(i));
                c.setStrokeStyle(withAlpha(k.TERM.yellow, 0.5 + 0.5 * pulse));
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
        k.text(c, w.name, x, ly, .{ .font = if (on) "600 11px " ++ k.SANS else "11px " ++ k.SANS, .color = if (on) (if (w.shipped) k.TEXT else k.TERM.yellow) else k.FAINT, .alignment = .center });
    }

    // Legend and tally.
    dot(c, 6, 14, k.WASM, 3);
    k.text(c, "standardized", 18, 18, .{ .font = "11px " ++ k.SANS, .color = k.MUTED });
    c.setStrokeStyle(k.TERM.yellow);
    c.setLineWidth(1.5);
    c.beginPath();
    c.arc(112, 14, 4, 0, k.pi * 2, null);
    c.stroke();
    k.text(c, "on the way", 122, 18, .{ .font = "11px " ++ k.SANS, .color = k.MUTED });
    k.text(c, fmt("{d} additions since the MVP", .{if (shown > 0) shown - 1 else 0}), W, 18, .{ .font = "600 12px " ++ k.MONO, .color = k.WASM, .alignment = .right });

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

// Neutral highlight for what changes; less loud than the accents.
const NOTE = "#d4d4d8";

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
    k.windowChrome(c, rx, wy, rw, wh, "page.zx", .{ .stroke = if (l0 > 3) withAlpha(k.ZIG, 0.45) else k.LINE });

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
            c.setStrokeStyle(NOTE);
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
        c.setFillStyle(withAlpha(NOTE, 0.08));
        c.fill(null);
        c.setStrokeStyle(withAlpha(NOTE, 0.6));
        c.stroke();
        k.text(c, "the one addition: importing .zx", rx + rw - 16, row0 - 22, .{ .font = "600 10px " ++ k.MONO, .color = NOTE, .alignment = .right });

        const ba = k.easeOut(k.progress(l1, 2.0, 0.5));
        c.setGlobalAlpha(fade * ba);
        bracket(c, rx + rw - 14, row0 + LH * 2 - 14, row0 + LH * 3 + 4, k.ZIG, "Zig");
        bracket(c, rx + rw - 14, row0 + LH * 4 - 14, row0 + LH * 8 + 4, k.HTML, "ZX");
        bracket(c, rx + rw - 14, row0 + LH * 9 - 14, row0 + LH * 10 + 4, k.ZIG, "Zig");
        c.setGlobalAlpha(fade);
    }

    // Notes under the windows.
    const ny = wy + wh + 28;
    if (!second) {
        const notes = [_]struct { s: []const u8, color: []const u8 }{
            .{ .s = "markup copied as-is", .color = k.HTML },
            .{ .s = "close void tags: <br />", .color = NOTE },
            .{ .s = "@{allocator}: optional if static", .color = NOTE },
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
