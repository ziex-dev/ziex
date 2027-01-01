const std = @import("std");
const ziex = @import("ziex");

// An app sets its own `zx` on `ui`, so there is only one of it.
pub fn build(b: *std.Build) void {
    _ = ziex.addTranslateZx(b, .{ .root_source_file = b.path("component/root.zx") }).addModule("ui");
}
