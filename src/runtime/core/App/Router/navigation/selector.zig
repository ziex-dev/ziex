const std = @import("std");

// Selects links to a route. Those with parameters may select a few more.
pub fn to(comptime path: []const u8) []const u8 {
    const first = std.mem.findAny(u8, path, ":*") orelse
        return "[href=\"" ++ path ++ "\"],[href^=\"" ++ path ++ "?\"],[href^=\"" ++ path ++ "#\"]";
    const start = "[href^=\"" ++ path[0..first] ++ "\"]";
    const last = std.mem.findScalarLast(u8, path, '/').?;
    if (last < first) return start;
    if (std.mem.findAny(u8, path[last..], ":*") != null) return start;
    const end = path[last..];
    return start ++ "[href$=\"" ++ end ++ "\"]," ++ start ++ "[href*=\"" ++ end ++ "?\"]," ++ start ++ "[href*=\"" ++ end ++ "#\"]";
}

test to {
    const t = std.testing;
    try t.expectEqualStrings("[href=\"/a\"],[href^=\"/a?\"],[href^=\"/a#\"]", comptime to("/a"));
    try t.expectEqualStrings("[href^=\"/og/\"]", comptime to("/og/*"));
    try t.expectEqualStrings("[href^=\"/u/\"]", comptime to("/u/:id/:tab"));
    try t.expectEqualStrings("[href^=\"/u/\"][href$=\"/api\"],[href^=\"/u/\"][href*=\"/api?\"],[href^=\"/u/\"][href*=\"/api#\"]", comptime to("/u/:id/api"));
}
