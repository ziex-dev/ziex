// Spec names (`HTMLCanvasElement`, `innerHTML`, `ELEMENT_NODE`, `u8-planar`) as Zig style names.
const std = @import("std");

const Allocator = std.mem.Allocator;

// Words the capitals alone don't show: `HTMLHRElement` is HTML, HR, Element.
const known = [_][]const u8{ "HTML", "CSS", "DOM", "GPU", "IDB", "OKLab", "RTC", "SVG", "USB", "XML", "XR" };

pub fn title(a: Allocator, name: []const u8) ![]const u8 {
    return join(a, name, .title);
}

pub fn camel(a: Allocator, name: []const u8) ![]const u8 {
    return join(a, name, .camel);
}

pub fn snake(a: Allocator, name: []const u8) ![]const u8 {
    return join(a, name, .snake);
}

const Case = enum { title, camel, snake };

fn join(a: Allocator, name: []const u8, case: Case) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it: Words = .{ .name = name };
    while (it.next()) |word| {
        if (case == .snake and out.items.len > 0) try out.append(a, '_');
        const capital = case == .title or (case == .camel and out.items.len > 0);
        for (word, 0..) |c, i| try out.append(a, if (capital and i == 0) std.ascii.toUpper(c) else std.ascii.toLower(c));
    }
    return out.toOwnedSlice(a);
}

const Words = struct {
    name: []const u8,
    i: usize = 0,

    fn next(it: *Words) ?[]const u8 {
        while (it.i < it.name.len and !std.ascii.isAlphanumeric(it.name[it.i])) it.i += 1;
        if (it.i == it.name.len) return null;
        const rest = it.name[it.i..];
        const word = rest[0..length(rest)];
        it.i += word.len;
        return word;
    }

    fn length(rest: []const u8) usize {
        const chunk = for (rest, 0..) |c, i| {
            if (!std.ascii.isAlphanumeric(c)) break rest[0..i];
        } else rest;

        for (known) |word| {
            if (std.mem.startsWith(u8, chunk, word) and !isLower(chunk, word.len)) return word.len;
        }
        // All capitals: `RGBA32F`, `I420P10`.
        for (chunk) |c| {
            if (std.ascii.isLower(c)) break;
        } else return chunk.len;

        var n: usize = 0;
        while (n < chunk.len and std.ascii.isUpper(chunk[n])) n += 1;
        // The last capital of a run starts the next word: `URLSearch`.
        if (n > 1 and isLower(chunk, n)) return n - 1;
        while (n < chunk.len and !std.ascii.isUpper(chunk[n])) n += 1;
        // `2D` stays whole.
        if (n < chunk.len and chunk[n] == 'D' and std.ascii.isDigit(chunk[n - 1]) and !isLower(chunk, n + 1)) n += 1;
        return n;
    }

    fn isLower(s: []const u8, i: usize) bool {
        return i < s.len and std.ascii.isLower(s[i]);
    }
};

test "names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][2][]const u8{
        .{ "HTMLCanvasElement", "HtmlCanvasElement" },
        .{ "HTMLHRElement", "HtmlHrElement" },
        .{ "HTMLDListElement", "HtmlDListElement" },
        .{ "HTMLIFrameElement", "HtmlIFrameElement" },
        .{ "CanvasRenderingContext2D", "CanvasRenderingContext2d" },
        .{ "WebGL2RenderingContext", "WebGl2RenderingContext" },
        .{ "XRWebGLLayer", "XrWebGlLayer" },
        .{ "XRCPUDepthInformation", "XrCpuDepthInformation" },
        .{ "XMLHttpRequest", "XmlHttpRequest" },
        .{ "RTCDTMFSender", "RtcDtmfSender" },
        .{ "RTCIceCandidate", "RtcIceCandidate" },
        .{ "URLSearchParams", "UrlSearchParams" },
        .{ "XPathResult", "XPathResult" },
        .{ "CSSOKLCH", "CssOklch" },
        .{ "CSSOKLab", "CssOklab" },
        .{ "GPU", "Gpu" },
        .{ "Path2D", "Path2d" },
    }) |case| try std.testing.expectEqualStrings(case[1], try title(a, case[0]));

    for ([_][2][]const u8{
        .{ "querySelector", "querySelector" },
        .{ "innerHTML", "innerHtml" },
        .{ "createElementNS", "createElementNs" },
        .{ "URL", "url" },
        .{ "Hz", "hz" },
        .{ "kHz", "kHz" },
        .{ "is2D", "is2d" },
        .{ "texImage2D9", "texImage2d9" },
        .{ "uniformMatrix2x3fv", "uniformMatrix2x3fv" },
        .{ "vertexAttribI4ui", "vertexAttribI4ui" },
        .{ "AddSearchProvider", "addSearchProvider" },
    }) |case| try std.testing.expectEqualStrings(case[1], try camel(a, case[0]));

    for ([_][2][]const u8{
        .{ "ELEMENT_NODE", "element_node" },
        .{ "MAX_3D_TEXTURE_SIZE", "max_3d_texture_size" },
        .{ "FLOAT_MAT2x3", "float_mat2x3" },
        .{ "I420P10", "i420p10" },
        .{ "u8-planar", "u8_planar" },
        .{ "optimizeSpeed", "optimize_speed" },
        .{ "eventInitDict", "event_init_dict" },
        .{ "GPUBufferUsage", "gpu_buffer_usage" },
        .{ "2d-array", "2d_array" },
    }) |case| try std.testing.expectEqualStrings(case[1], try snake(a, case[0]));
}
