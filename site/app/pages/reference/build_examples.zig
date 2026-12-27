// `build.zig` snippets for /learn and /reference. The site's own build.zig compiles them
// against the real build API, so a stale one fails the build.

// --- build manual ---
pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const app_exe = b.addExecutable(.{
        .name = "ziex_app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    _ = try ziex.init(b, app_exe, .{});
}

// --- enable kv ---
fn enableKv(b: *std.Build, app_exe: *std.Build.Step.Compile) !void {
    _ = try ziex.init(b, app_exe, .{
        .app = .{ .features = .{ .kv = .enabled } },
    });
}

// --- enable db ---
fn enableDb(b: *std.Build, app_exe: *std.Build.Step.Compile) !void {
    _ = try ziex.init(b, app_exe, .{
        .app = .{ .features = .{ .sqlite = .enabled } },
    });
}

// --- enable cache ---
fn enableCache(b: *std.Build, app_exe: *std.Build.Step.Compile) !void {
    _ = try ziex.init(b, app_exe, .{
        .app = .{ .features = .{ .cache = .enabled } },
    });
}

// --- features ---
fn features(b: *std.Build, app_exe: *std.Build.Step.Compile) !void {
    _ = try ziex.init(b, app_exe, .{
        .app = .{ .features = .{
            .kv = .enabled,
            .postgres = .enabled,
            .bucket = .{ .server = .{ .provider = .s3 } },
            .email = .{ .server = .{ .provider = .smtp } },
        } },
    });
}

// --- telemetry ---
fn telemetry(b: *std.Build, app_exe: *std.Build.Step.Compile) !void {
    _ = try ziex.init(b, app_exe, .{
        .app = .{ .features = .{
            .telemetry = .{ .server = .{ .http = true } },
        } },
    });
}

// --- options ---
fn options(b: *std.Build, app_exe: *std.Build.Step.Compile) !void {
    _ = try ziex.init(b, app_exe, .{
        .app = .{
            .base_path = "/shop",
            .static = .{ .compress = &.{.gzip} },
            .features = .{ .kv = .enabled },
        },
        .cli = .{ .steps = .{ .dev = "dev", .serve = "serve", .bundle = "bundle" } },
    });
}

// --- tailwind ---
fn tailwind(b: *std.Build) void {
    const css = tailwindcss.addBuild(b, .{
        .config = .{ .input = b.path("app/styles/tailwind.css") },
    });
    const install = b.addInstallFile(css.file, "static/assets/tailwind.css");
    b.package.default_step.dependOn(&install.step);
}

// --- end ---
comptime {
    _ = .{ &build, &enableKv, &enableDb, &enableCache, &features, &telemetry, &options, &tailwind };
}

const tailwindcss = @import("tailwindcss");
const ziex = @import("ziex");
const std = @import("std");
