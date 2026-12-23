const std = @import("std");
const Builder = @import("../dev/Builder.zig");
const tui = @import("../../tui/main.zig");

const Colors = tui.Colors;

/// Step name limit when the terminal width is unknown.
const max_step_columns = 48;
/// Below this the step name is dropped rather than squeezed.
const min_step_columns = 8;
const max_phase_columns = 20;

/// Status line for an in-flight build step, e.g. `Rebuilding playground.worker [3/10 · sema 412]`.
/// `columns` is the room on the line; the step name gives way first, then the phase.
pub fn formatStepProgress(buf: []u8, label: []const u8, progress: Builder.StepProgress, columns: ?usize) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    writeStepProgress(&w, label, progress, columns) catch return label;
    return w.buffered();
}

fn writeStepProgress(w: *std.Io.Writer, label: []const u8, progress: Builder.StepProgress, columns: ?usize) std.Io.Writer.Error!void {
    var counts_buf: [64]u8 = undefined;
    var counts = countsText(&counts_buf, progress, true);
    var step_buf: [std.Progress.Node.max_name_len + prerender_step.len + 1]u8 = undefined;
    const step = if (prerenderedPage(progress)) |page|
        std.fmt.bufPrint(&step_buf, "{s} {s}", .{ prerender_step, page }) catch prerender_step
    else if (progress.step) |s| stepLabel(s) else null;

    // label, space, step, space, counts
    var step_columns: usize = max_step_columns;
    if (columns) |room| {
        const fixed = width(label) + 1 + width(counts) + @intFromBool(step != null);
        if (step != null and room -| fixed < min_step_columns and progress.phase != null) {
            counts = countsText(&counts_buf, progress, false);
        }
        step_columns = @min(max_step_columns, room -| (width(label) + 2 + width(counts)));
    }

    try w.print("{s}{s}{s}{s}", .{ Colors.cyan, Colors.bold, label, Colors.reset });
    if (step) |s| {
        if (step_columns >= min_step_columns) {
            const shown = truncate(s, step_columns);
            try w.print(" {s}{s}", .{ shown.text, shown.ellipsis });
        }
    } else {
        try w.writeAll("...");
    }
    try w.print(" {s}{s}{s}", .{ Colors.dim, counts, Colors.reset });
}

/// `[3/10 · sema 412]`; the phase only when `with_phase`.
fn countsText(buf: []u8, progress: Builder.StepProgress, with_phase: bool) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    writeCounts(&w, progress, with_phase) catch return "";
    return w.buffered();
}

fn writeCounts(w: *std.Io.Writer, progress: Builder.StepProgress, with_phase: bool) std.Io.Writer.Error!void {
    try w.print("[{d}/{d}", .{ progress.completed, progress.total });
    if (with_phase) if (progress.phase) |phase| {
        if (prerenderedPage(progress) != null) {
            if (phase.total > 0) try w.print(" · {d}/{d}", .{ phase.completed, phase.total });
            return w.writeByte(']');
        }
        const name = truncate(phaseLabel(phase.name), max_phase_columns);
        try w.print(" · {s}{s}", .{ name.text, name.ellipsis });
        if (phase.total > 0) {
            try w.print(" {d}/{d}", .{ phase.completed, phase.total });
        } else if (phase.completed > 0) {
            try w.print(" {d}", .{phase.completed});
        }
    };
    try w.writeByte(']');
}

// Named in `init.zig`; `static.zig` reports the page as its phase.
const prerender_step = "prerender";

/// The page a running prerender step is on.
pub fn prerenderedPage(progress: Builder.StepProgress) ?[]const u8 {
    if (!std.mem.eql(u8, progress.step orelse return null, prerender_step)) return null;
    return if (progress.phase) |phase| phase.name else null;
}

const phase_labels: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "Semantic Analysis", "sema" },
    .{ "Code Generation", "codegen" },
    .{ "Linking", "link" },
    .{ "LLVM Emit Object", "llvm" },
    .{ "LLVM Emit Binary", "llvm" },
    .{ "AST Lowering", "astgen" },
    .{ "Parse", "parse" },
    .{ "Flush", "flush" },
});

fn phaseLabel(name: []const u8) []const u8 {
    return phase_labels.get(name) orelse name;
}

/// The artifact a step builds, without Zig's and Ziex's decoration:
/// `compile exe worker-pages.playground.worker Debug wasm32-freestanding` -> `playground.worker`.
pub fn stepLabel(step: []const u8) []const u8 {
    const compile_prefix = "compile ";
    if (!std.mem.startsWith(u8, step, compile_prefix)) return step;

    // `compile <kind> <name> <optimize> <target>`, or `compile test <optimize> <target>`.
    var words: [5][]const u8 = undefined;
    var len: usize = 0;
    var it = std.mem.tokenizeScalar(u8, step[compile_prefix.len..], ' ');
    while (it.next()) |word| : (len += 1) {
        if (len == words.len) return step;
        words[len] = word;
    }
    var name = switch (len) {
        4 => words[1],
        3 => words[0],
        else => return step,
    };
    // `worker-<dotted path>` from `init.zig`'s worker builds.
    if (std.mem.startsWith(u8, name, "worker-")) {
        name = name["worker-".len..];
        if (std.mem.startsWith(u8, name, "pages.")) name = name["pages.".len..];
    }
    return name;
}

const Truncated = struct { text: []const u8, ellipsis: []const u8 };

/// Cuts `text` to `max_columns`, counting the ellipsis.
fn truncate(text: []const u8, max_columns: usize) Truncated {
    if (width(text) <= max_columns) return .{ .text = text, .ellipsis = "" };
    if (max_columns == 0) return .{ .text = "", .ellipsis = "" };
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var n: usize = 0;
    while (n + 1 < max_columns and it.nextCodepointSlice() != null) n += 1;
    return .{ .text = text[0..it.i], .ellipsis = "…" };
}

/// Columns of plain text; one per codepoint.
fn width(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

test stepLabel {
    try std.testing.expectEqualStrings("playground.worker", stepLabel("compile exe worker-pages.playground.worker Debug wasm32-freestanding"));
    try std.testing.expectEqualStrings("server", stepLabel("compile exe server Debug native"));
    try std.testing.expectEqualStrings("test", stepLabel("compile test Debug native"));
    try std.testing.expectEqualStrings("install public/", stepLabel("install public/"));
}

test formatStepProgress {
    var buf: [256]u8 = undefined;
    const progress: Builder.StepProgress = .{
        .step = "compile exe worker-pages.playground.worker Debug wasm32-freestanding",
        .completed = 153,
        .total = 169,
        .phase = .{ .name = "Semantic Analysis", .completed = 4, .total = 0 },
    };
    const style = Colors.cyan ++ Colors.bold ++ "Rebuilding" ++ Colors.reset;
    const dim = " " ++ Colors.dim;

    try std.testing.expectEqualStrings(
        style ++ " playground.worker" ++ dim ++ "[153/169 · sema 4]" ++ Colors.reset,
        formatStepProgress(&buf, "Rebuilding", progress, null),
    );
    // Narrow: the step name is cut first.
    try std.testing.expectEqualStrings(
        style ++ " playgro…" ++ dim ++ "[153/169 · sema 4]" ++ Colors.reset,
        formatStepProgress(&buf, "Rebuilding", progress, 38),
    );
    // Narrower: the phase goes, then the step name.
    try std.testing.expectEqualStrings(
        style ++ " playground" ++ "…" ++ dim ++ "[153/169]" ++ Colors.reset,
        formatStepProgress(&buf, "Rebuilding", progress, 32),
    );
    try std.testing.expectEqualStrings(
        style ++ dim ++ "[153/169]" ++ Colors.reset,
        formatStepProgress(&buf, "Rebuilding", progress, 20),
    );
}

test "formatStepProgress: names the page being prerendered" {
    var buf: [256]u8 = undefined;
    const style = Colors.cyan ++ Colors.bold ++ "Building" ++ Colors.reset;
    const dim = " " ++ Colors.dim;
    var progress: Builder.StepProgress = .{
        .step = "prerender",
        .completed = 9,
        .total = 10,
        .phase = .{ .name = "/docs", .completed = 0, .total = 0 },
    };
    try std.testing.expectEqualStrings(
        style ++ " prerender /docs" ++ dim ++ "[9/10]" ++ Colors.reset,
        formatStepProgress(&buf, "Building", progress, null),
    );
    progress.phase = .{ .name = "/posts/intro", .completed = 2, .total = 9 };
    try std.testing.expectEqualStrings(
        style ++ " prerender /posts/intro" ++ dim ++ "[9/10 · 2/9]" ++ Colors.reset,
        formatStepProgress(&buf, "Building", progress, null),
    );
    progress.phase = null;
    try std.testing.expectEqualStrings(
        style ++ " prerender" ++ dim ++ "[9/10]" ++ Colors.reset,
        formatStepProgress(&buf, "Building", progress, null),
    );
}
