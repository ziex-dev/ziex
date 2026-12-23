const std = @import("std");

pub const ziex_cache_dirname = "ziex";
pub const transpile_store_dirname = "tnsn";
// What the transpiler writes beside an app's own files, named so that they can't clash.
pub const app_filename = "__$app.zig";
// `app_filename` for the browser build.
pub const client_app_filename = "__$app.client.zig";
// Imports every `style.zig` of the app.
pub const styles_filename = "__$app.styles.zig";

// The manifest again, beside `app_filename`: at a fixed path, so the app compiles again only when
// its contents change.
pub const manifest_filename = "__$app.manifest.zon";

// Only the names in the `style.zig` beside it. Pages import this instead, so editing a rule
// doesn't recompile the app. As long as "style.zig", which keeps source positions.
pub const style_names_filename = "__css.zig";

// Whether a `style.zig` is a stylesheet, and not some other code with that name.
pub fn isStylesheet(source: []const u8) bool {
    return std.mem.find(u8, source, "zx.Style") != null or std.mem.find(u8, source, "zx.style") != null;
}
// Zig's own default, used when neither `--cache-dir` nor ZIG_LOCAL_CACHE_DIR is set.
pub const default_local_cache_dir = ".zig-cache";
pub const default_manifest_relpath = std.fmt.comptimePrint("{f}", .{
    std.Io.Dir.path.fmtJoin(&.{ "manifest", "app.zon" }),
});

/// Filesystem-routing dirs under the app root; their route files are the transpile roots.
pub const route_dirnames = [_][]const u8{ "pages", "routes" };

/// Route files (`page.zx`, `route.zig`, …) that the generated `__$app.zig` imports.
pub fn isRouteRoot(basename: []const u8) bool {
    const ext = std.Io.Dir.path.extension(basename);
    const exts = [_][]const u8{ ".zx", ".mdzx", ".md", ".zig" };
    const stems = [_][]const u8{ "page", "layout", "error", "route", "proxy", "notfound", "worker" };
    for (exts) |e| {
        if (!std.mem.eql(u8, ext, e)) continue;
        for (stems) |s| if (std.mem.eql(u8, basename[0 .. basename.len - ext.len], s)) return true;
    }
    return false;
}
