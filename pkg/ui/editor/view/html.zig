const std = @import("std");
const Writer = std.Io.Writer;

pub fn escape(w: *Writer, text: []const u8) Writer.Error!void {
    var from: usize = 0;
    for (text, 0..) |c, i| {
        const as = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            else => continue,
        };
        try w.writeAll(text[from..i]);
        try w.writeAll(as);
        from = i + 1;
    }
    try w.writeAll(text[from..]);
}
