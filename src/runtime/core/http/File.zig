/// TODO: get rid of File interface and probably just have reader in file field of MFD.
pub const File = @This();

const std = @import("std");

/// Original filename as reported by the browser (empty string when absent).
name: []const u8 = "",

/// MIME type of the file, e.g. `"image/png"` (empty string when unknown).
content_type: []const u8 = "",

/// File size in bytes.
/// For future streaming readers this may be 0 if the size is not yet known.
size: usize = 0,

/// The file content; read through `&file.reader`.
reader: std.Io.Reader = .fixed(""),

// `File{ name: "a.png", content_type: "image/png", size: 1024 }`.
pub fn format(self: File, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("File{{ name: \"{s}\", content_type: \"{s}\", size: {d} }}", .{ self.name, self.content_type, self.size });
}

/// Build a File backed by an in-memory byte slice.
pub fn fromBytes(bytes: []const u8, name: []const u8, content_type: []const u8) File {
    return .{ .name = name, .content_type = content_type, .size = bytes.len, .reader = .fixed(bytes) };
}
