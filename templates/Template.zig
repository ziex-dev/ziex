//! Files `zx init` writes. The build copies `sources` beside this file into the cache and
//! embeds from there: built from inside `templates/_base`, that dir is the root package
//! and Zig won't embed its files into ziex's.
const base = "_base/";
const docker = "_docker/";

pub const TemplateFile = struct {
    pub const Name = enum { starter, docker };

    name: ?Name = null,
    path: []const u8,
    content: []const u8,
};

pub const Source = struct {
    name: ?TemplateFile.Name = null,
    dir: []const u8 = base,
    path: []const u8,
};

pub const sources = [_]Source{
    // Shared
    .{ .path = "build.zig.zon" },
    .{ .path = "build.zig" },
    .{ .path = "app/main.zig" },
    .{ .path = "README.md" },
    .{ .path = "app/assets/style.css" },
    .{ .path = "app/public/favicon.ico" },
    .{ .path = "app/pages/layout.zx" },
    .{ .path = "app/pages/page.zx" },
    .{ .path = "app/pages/client.zx" },
    .{ .path = "app/pages/form/page.zx" },
    .{ .path = "app/pages/actions/page.zx" },
    .{ .path = "app/pages/events/page.zx" },
    .{ .path = "app/pages/db/page.zx" },
    .{ .path = "app/pages/kv/page.zx" },
    .{ .path = ".gitignore" },
    .{ .path = ".gitattributes" },

    // Docker
    .{ .name = .docker, .dir = docker, .path = "Dockerfile" },
    .{ .name = .docker, .dir = docker, .path = "compose.yml" },
    .{ .name = .docker, .dir = docker, .path = ".dockerignore" },
};

pub const files = blk: {
    var out: [sources.len]TemplateFile = undefined;
    for (sources, &out) |src, *file| file.* = .{
        .name = src.name,
        .path = src.path,
        .content = @embedFile(src.dir ++ src.path),
    };
    const final = out;
    break :blk final;
};
