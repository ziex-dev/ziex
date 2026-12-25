/// Extract specific line ranges from content (1-indexed, inclusive)
/// Similar to cli/init.zig's line extraction for templates
pub fn extractLines(allocator: zx.Allocator, content: []const u8, line_ranges: []const struct { u32, u32 }) []const u8 {
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);

    var line_iter = std.mem.splitScalar(u8, content, '\n');
    var line_n: u32 = 1;
    var first_line = true;

    while (line_iter.next()) |line| {
        for (line_ranges) |line_range| {
            const start, const end = line_range;
            if (line_n >= start and line_n <= end) {
                if (!first_line) {
                    result.append(allocator, '\n') catch unreachable;
                }
                result.appendSlice(allocator, line) catch unreachable;
                first_line = false;
                break;
            }
        }
        line_n += 1;
    }

    return allocator.dupe(u8, result.items) catch unreachable;
}

/// Helper function to find minimum indentation in non-empty lines
pub fn findMinIndent(lines: []const []const u8, first_non_empty: usize, last_non_empty: usize) usize {
    var min_indent: usize = std.math.maxInt(usize);
    for (lines[first_non_empty .. last_non_empty + 1]) |line| {
        if (std.mem.trim(u8, line, " \t").len > 0) {
            var indent: usize = 0;
            for (line) |char| {
                if (char == ' ' or char == '\t') {
                    indent += 1;
                } else {
                    break;
                }
            }
            if (indent < min_indent) {
                min_indent = indent;
            }
        }
    }
    return if (min_indent == std.math.maxInt(usize)) 0 else min_indent;
}

/// Helper function to remove common leading indentation
pub fn removeCommonIndentation(allocator: zx.Allocator, content: []const u8) []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);

    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        lines.append(allocator, line) catch unreachable;
    }

    if (lines.items.len == 0) {
        return allocator.dupe(u8, "") catch unreachable;
    }

    // Find first and last non-empty lines
    var first_non_empty: ?usize = null;
    var last_non_empty: ?usize = null;
    for (lines.items, 0..) |line, i| {
        if (std.mem.trim(u8, line, " \t").len > 0) {
            if (first_non_empty == null) {
                first_non_empty = i;
            }
            last_non_empty = i;
        }
    }

    if (first_non_empty == null) {
        return allocator.dupe(u8, "") catch unreachable;
    }

    const first = first_non_empty.?;
    const last = last_non_empty.?;

    // Find minimum indentation
    const min_indent = findMinIndent(lines.items, first, last);

    // Build result with indentation removed
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);

    for (lines.items[first .. last + 1], 0..) |line, i| {
        if (i > 0) {
            result.append(allocator, '\n') catch unreachable;
        }
        if (std.mem.trim(u8, line, " \t").len > 0) {
            const start = @min(min_indent, line.len);
            result.appendSlice(allocator, line[start..]) catch unreachable;
        } else {
            result.appendSlice(allocator, line) catch unreachable;
        }
    }

    return allocator.dupe(u8, result.items) catch unreachable;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentContinue(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn shouldStripDedupePrefix(token: []const u8, sep: usize) bool {
    if (sep == 0 or sep + 2 >= token.len) return false;

    const prefix = token[0..sep];
    const rest = token[sep + 2 ..];
    if (prefix.len == 0 or rest.len == 0) return false;

    // Keep this conservative to avoid rewriting random snake_case names.
    return std.ascii.isUpper(prefix[0]) and isIdentStart(rest[0]);
}

/// Strip dedupe prefixes in identifiers, e.g. `Learn__Page` -> `Page`.
pub fn stripDedupePrefixes(allocator: zx.Allocator, content: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    var i: usize = 0;
    while (i < content.len) {
        const ch = content[i];
        if (isIdentStart(ch)) {
            const start = i;
            i += 1;
            while (i < content.len and isIdentContinue(content[i])) : (i += 1) {}

            const token = content[start..i];
            if (std.mem.find(u8, token, "__")) |sep| {
                if (shouldStripDedupePrefix(token, sep)) {
                    out.appendSlice(allocator, token[sep + 2 ..]) catch unreachable;
                    continue;
                }
            }

            out.appendSlice(allocator, token) catch unreachable;
            continue;
        }

        out.append(allocator, ch) catch unreachable;
        i += 1;
    }

    return allocator.dupe(u8, out.items) catch unreachable;
}

pub fn renderComponentToHtml(allocator: zx.Allocator, component: zx.Component) []const u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    component.render(&aw.writer, .{}) catch unreachable;
    return allocator.dupe(u8, aw.written()) catch unreachable;
}

/// Extract a section by marker comment, e.g. "Control Flow: if"
/// The marker format is: // --- <section> ---
pub fn extractSection(allocator: zx.Allocator, content: []const u8, section: []const u8) []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);

    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        lines.append(allocator, line) catch unreachable;
    }

    if (lines.items.len == 0) {
        return allocator.dupe(u8, "") catch unreachable;
    }

    const prefix = "// --- ";
    const suffix = " ---";
    var start_index: ?usize = null;

    for (lines.items, 0..) |line, i| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, prefix) and std.mem.endsWith(u8, trimmed, suffix)) {
            const inner = trimmed[prefix.len .. trimmed.len - suffix.len];
            if (std.mem.eql(u8, inner, section)) {
                start_index = i + 1;
                break;
            }
        }
    }

    if (start_index == null or start_index.? >= lines.items.len) {
        return allocator.dupe(u8, "") catch unreachable;
    }

    var end_index: usize = lines.items.len;
    for (lines.items[start_index.?..], 0..) |line, j| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, prefix) and std.mem.endsWith(u8, trimmed, suffix)) {
            end_index = start_index.? + j;
            break;
        }
    }

    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);

    for (lines.items[start_index.?..end_index], 0..) |line, i| {
        if (i > 0) {
            result.append(allocator, '\n') catch unreachable;
        }
        result.appendSlice(allocator, line) catch unreachable;
    }

    const dedented = removeCommonIndentation(allocator, result.items);
    return stripDedupePrefixes(allocator, dedented);
}

// Extract only the top-level `fn` declarations and `pub const options` lines of a section,
// so docs show signatures taken from code that compiles.
pub fn extractSignatures(allocator: zx.Allocator, content: []const u8, section: []const u8) []const u8 {
    const body = extractSection(allocator, content, section);
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);

    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| {
        const is_fn = std.mem.startsWith(u8, line, "fn ") or std.mem.startsWith(u8, line, "pub fn ");
        const is_options = std.mem.startsWith(u8, line, "pub const options");
        if (!is_fn and !is_options) continue;

        var sig = std.mem.trimEnd(u8, line, " \t");
        if (is_fn and std.mem.endsWith(u8, sig, " {")) sig = sig[0 .. sig.len - 2];
        if (result.items.len > 0) result.append(allocator, '\n') catch unreachable;
        result.appendSlice(allocator, sig) catch unreachable;
    }

    return allocator.dupe(u8, result.items) catch unreachable;
}

/// Extract a section that is wrapped in a helper function body (e.g. unwrap__...)
/// and return only the function body content with normalized indentation.
pub fn extractUnwrapSection(allocator: zx.Allocator, content: []const u8, section: []const u8) []const u8 {
    return stripDiscardPrefixLines(allocator, extractBody(allocator, content, section));
}

// The body of the section's function as written, `_ = ` included.
pub fn extractBody(allocator: zx.Allocator, content: []const u8, section: []const u8) []const u8 {
    const wrapped = extractSection(allocator, content, section);
    const open = std.mem.findScalar(u8, wrapped, '{') orelse return wrapped;

    var depth: usize = 0;
    var in_string = false;
    var string_char: ?u8 = null;
    var i = open;

    while (i < wrapped.len) : (i += 1) {
        const ch = wrapped[i];

        if (!in_string and ch == '/' and i + 1 < wrapped.len and wrapped[i + 1] == '/') {
            // Skip line comments so apostrophes/braces in comments don't affect parsing.
            i += 2;
            while (i < wrapped.len and wrapped[i] != '\n') : (i += 1) {}
            continue;
        }

        if (ch == '"') {
            var escaped = false;
            if (i > 0) {
                var backslashes: usize = 0;
                var j = i - 1;
                while (wrapped[j] == '\\') {
                    backslashes += 1;
                    if (j == 0) break;
                    j -= 1;
                }
                escaped = (backslashes % 2) == 1;
            }

            if (!escaped) {
                if (!in_string) {
                    in_string = true;
                    string_char = ch;
                } else if (string_char == ch) {
                    in_string = false;
                    string_char = null;
                }
            }
        }

        if (in_string) continue;

        if (ch == '{') {
            depth += 1;
        } else if (ch == '}') {
            if (depth == 0) break;
            depth -= 1;
            if (depth == 0 and i > open + 1) {
                return uncommentIfCommentOnly(allocator, removeCommonIndentation(allocator, wrapped[open + 1 .. i]));
            }
        }
    }

    return wrapped;
}

fn uncommentIfCommentOnly(allocator: zx.Allocator, content: []const u8) []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);

    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        lines.append(allocator, line) catch unreachable;
    }

    var has_non_empty = false;
    for (lines.items) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) continue;
        has_non_empty = true;
        if (!std.mem.startsWith(u8, trimmed, "//")) return content;
    }

    if (!has_non_empty) return content;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    for (lines.items, 0..) |line, i| {
        if (i > 0) out.append(allocator, '\n') catch unreachable;

        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) continue;

        var uncommented = trimmed[2..];
        if (uncommented.len > 0 and uncommented[0] == ' ') {
            uncommented = uncommented[1..];
        }
        out.appendSlice(allocator, uncommented) catch unreachable;
    }

    return removeCommonIndentation(allocator, out.items);
}

fn stripDiscardPrefixLines(allocator: zx.Allocator, content: []const u8) []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);

    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        lines.append(allocator, line) catch unreachable;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    for (lines.items, 0..) |line, i| {
        if (i > 0) out.append(allocator, '\n') catch unreachable;

        var indent: usize = 0;
        while (indent < line.len and (line[indent] == ' ' or line[indent] == '\t')) : (indent += 1) {}

        const rest = line[indent..];
        if (std.mem.startsWith(u8, rest, "_ = ")) {
            out.appendSlice(allocator, line[0..indent]) catch unreachable;
            out.appendSlice(allocator, rest[4..]) catch unreachable;
        } else {
            out.appendSlice(allocator, line) catch unreachable;
        }
    }

    return allocator.dupe(u8, out.items) catch unreachable;
}

// A whole file as a snippet, without the `zx` import at its end.
pub fn withoutImports(comptime source: []const u8) []const u8 {
    return comptime std.mem.cutSuffix(u8, source, "\nconst zx = @import(\"zx\");\n") orelse @compileError("docs: a snippet file should end with its zx import");
}

/// Extract content inside return (...) for ZX code
pub fn extractZxReturnContent(allocator: zx.Allocator, content: []const u8) []const u8 {
    const return_pattern = "return (";
    if (std.mem.find(u8, content, return_pattern)) |start_idx| {
        var depth: usize = 1;
        var i = start_idx + return_pattern.len;
        while (i < content.len and depth > 0) {
            if (content[i] == '(') {
                depth += 1;
            } else if (content[i] == ')') {
                depth -= 1;
                if (depth == 0) {
                    return allocator.dupe(u8, content[start_idx + return_pattern.len .. i]) catch unreachable;
                }
            }
            i += 1;
        }
    }
    return allocator.dupe(u8, content) catch unreachable;
}

/// Extract content after return statement for Zig code (until semicolon)
pub fn extractZigReturnContent(allocator: zx.Allocator, content: []const u8) []const u8 {
    const return_pattern = "return ";
    if (std.mem.find(u8, content, return_pattern)) |start_idx| {
        var depth: usize = 0;
        var in_string = false;
        var string_char: ?u8 = null;
        var i = start_idx + return_pattern.len;

        while (i < content.len) {
            const char = content[i];

            // Handle string literals
            if (char == '"' or char == '\'') {
                // Check if previous character is not a backslash (or if backslash is escaped)
                var is_escaped = false;
                if (i > start_idx + return_pattern.len) {
                    var backslash_count: usize = 0;
                    var j = i - 1;
                    while (j >= start_idx + return_pattern.len and content[j] == '\\') {
                        backslash_count += 1;
                        j -= 1;
                    }
                    is_escaped = (backslash_count % 2) == 1;
                }

                if (!is_escaped) {
                    if (!in_string) {
                        in_string = true;
                        string_char = char;
                    } else if (char == string_char) {
                        in_string = false;
                        string_char = null;
                    }
                }
            }

            // Only process brackets/braces/parentheses outside of strings
            if (!in_string) {
                if (char == '(' or char == '{' or char == '[') {
                    depth += 1;
                } else if (char == ')' or char == '}' or char == ']') {
                    depth -= 1;
                } else if (char == ';' and depth == 0) {
                    return allocator.dupe(u8, content[start_idx + return_pattern.len .. i]) catch unreachable;
                }
            }

            i += 1;
        }
    }
    return allocator.dupe(u8, content) catch unreachable;
}

const zx = @import("zx");
const std = @import("std");
const builtin = @import("builtin");
const highlight = @import("highlight.zig");

pub const Token = @import("lang").Highlight.Token;

// Empty on freestanding, which has no `lang`.
pub fn highlightTokens(allocator: std.mem.Allocator, source: []const u8) ![]Token {
    if (builtin.os.tag == .freestanding) return &.{};
    return highlight.tokens(allocator, source);
}

pub fn highlightZx(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    if (builtin.os.tag == .freestanding) return allocator.dupe(u8, source);
    return highlight.html(allocator, source);
}

pub fn formatLargeNumber(n: f64) []const u8 {
    if (n >= 1000) {
        const k = n / 1000;
        if (k >= 10) {
            return std.fmt.comptimePrint("{d:.0}k", .{k});
        } else {
            return std.fmt.comptimePrint("{d:.1}k", .{k});
        }
    }
    return std.fmt.comptimePrint("{d:.0}", .{n});
}

pub fn formatMemory(mb: f64) []const u8 {
    return std.fmt.comptimePrint("{d:.1} MB", .{mb});
}

pub fn formatRequests(n: f64) []const u8 {
    const int_val = @as(u32, @intFromFloat(@round(n)));
    if (int_val >= 1000) {
        return std.fmt.comptimePrint("{d},{d:0>3}", .{ int_val / 1000, int_val % 1000 });
    }
    return std.fmt.comptimePrint("{d}", .{int_val});
}

pub fn formatLatency(ms: f64) []const u8 {
    return std.fmt.comptimePrint("{d:.2} ms", .{ms});
}

pub fn formatMicros(us: f64) []const u8 {
    return formatRequests(us) ++ " µs";
}

pub fn formatCount(n: f64) []const u8 {
    return std.fmt.comptimePrint("{d:.1}", .{n});
}

pub fn formatSpread(pct: f64) []const u8 {
    return std.fmt.comptimePrint("{d:.1}%", .{pct});
}

pub fn formatBytes(bytes: f64) []const u8 {
    return std.fmt.comptimePrint("{d:.1} KB", .{bytes / 1000});
}

/// A value relative to the best one: "1×", "0.68×", "1.5×", "41×".
pub fn formatRatio(ratio: f64) []const u8 {
    if (ratio == 1) return "1×";
    if (ratio < 1) return std.fmt.comptimePrint("{d:.2}×", .{ratio});
    if (ratio >= 10) return std.fmt.comptimePrint("{d:.0}×", .{ratio});
    return std.fmt.comptimePrint("{d:.1}×", .{ratio});
}

pub fn formatBuildTime(s: f64) []const u8 {
    const int_s = @as(u32, @intFromFloat(s));
    if (int_s >= 60) {
        const mins = int_s / 60;
        const secs = int_s % 60;
        return std.fmt.comptimePrint("{d}m {d}s", .{ mins, secs });
    }
    return std.fmt.comptimePrint("{d}s", .{int_s});
}

pub fn formatImageSize(mb: f64) []const u8 {
    if (mb >= 1000) {
        const gb = mb / 1000;
        return std.fmt.comptimePrint("{d:.1} GB", .{gb});
    }
    return std.fmt.comptimePrint("{d} MB", .{@as(u32, @intFromFloat(mb))});
}

pub fn formatColdStart(ms: f64) []const u8 {
    return std.fmt.comptimePrint("{d} ms", .{@as(u32, @intFromFloat(ms))});
}

pub fn formatCpuPeak(pct: f64) []const u8 {
    return std.fmt.comptimePrint("{d:.1}%", .{pct});
}

pub fn formatBinarySize(mb: f64) []const u8 {
    if (mb == 0) return "N/A";
    return std.fmt.comptimePrint("{d:.1} MB", .{mb});
}

pub fn randInt(io: std.Io, comptime T: type) T {
    var x: T = undefined;
    io.random(@ptrCast(&x));
    return x;
}

pub fn buildId(io: std.Io, allocator: std.mem.Allocator) []const u8 {
    return allocator.print("{x}", .{randInt(io, u32)}) catch @panic("failed to print build id");
}
