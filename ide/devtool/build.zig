const std = @import("std");
const ziex = @import("ziex");
const esbuild = @import("esbuild");

const manifest = @import("extension/manifest.zig");
const zon = @import("build.zig.zon");

const Platform = enum {
    extension,
    development,
};

pub fn build(b: *std.Build) !void {
    // --- Target and Optimize from `zig build` arguments ---
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const build_options = b.addOptions();
    const platform = b.option(Platform, "platform", "Platform to build for") orelse .development;
    build_options.addOption(Platform, "platform", platform);
    build_options.addOption([]const u8, "version", zon.version);

    const exe = b.addExecutable(.{
        .name = "ziex_devtool",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{},
        }),
    });

    const ziex_b = try ziex.init(b, exe, .{
        .cli = .{ .build = .enabled, .optimize = optimize },
        .app = .{
            .base_path = switch (platform) {
                .extension => "/pages/",
                else => null,
            },
            // Same repo, so the bindings always match the wasm.
            .client = .{ .bindings = .{ .build = .enabled } },
            // The SQL studio keeps its query tabs in `zx.kv`.
            .features = .{ .kv = .{ .client = .enabled } },
        },
    });
    ziex_b.addImport("build_options", build_options.createModule());

    // The Storage panel
    const ui_dep = b.dependency("ui", .{});
    const ui_mod = ui_dep.module("ui");
    ui_mod.addImport("zx", ziex_b.zx_module);
    ui_dep.module("editor").addImport("zx", ziex_b.zx_module);
    ziex_b.addImport("ui", ui_mod);
    ziex_b.addImport("editor_core", ui_dep.module("editor_core"));
    // Highlights project files with tree-sitter, in a Web Worker that links its C.
    if (ziex_b.worker("pages/storage")) |worker| {
        const dep = b.dependency("ui", .{
            .target = worker.libcTarget(),
            // Parsing takes several times longer unoptimized.
            .optimize = if (worker.optimize == .debug) .safe else worker.optimize,
            .grammars = @as([]const []const u8, &.{ "zx", "css", "html", "json", "javascript" }),
        });
        const syntax = dep.module("syntax");
        worker.linkLibc(syntax);
        worker.addImport("syntax", syntax);
        worker.addImport("editor_core", dep.module("editor_core"));
    }
    for ([_][]const u8{ "editor.css", "studio.css" }) |name| {
        b.package.default_step.dependOn(&b.addInstallFile(ui_dep.namedLazyPath(name), b.fmt("static/assets/ui/{s}", .{name})).step);
    }

    const is_release = optimize != .debug;

    const branding_dep = b.dependency("branding", .{});
    const install_branding = b.addInstallDirectory(.{
        .source_dir = branding_dep.path("compressed"),
        .install_dir = .prefix,
        .install_subdir = "static/assets/branding",
        .include_extensions = &.{"png"},
    });
    b.package.default_step.dependOn(&install_branding.step);

    // Panel pages, exported once and shared by every browser
    const pages_export = b.addRunArtifact(ziex_b.cli.exe orelse @panic("ziex: cli.build requires a from-source zx artifact"));
    pages_export.addArgs(&.{ "build", "--static", "--build-args", "-Dplatform=extension", "--outdir" });
    const pages_dir = pages_export.addOutputDirectoryArg2("pages", .{});
    // The export runs a nested zig build whose inputs zig can't track
    pages_export.has_side_effects = true;

    const extension_step = b.step("extension", "Build all browser extensions");
    for (std.enums.values(manifest.Browser)) |browser| {
        const name = @tagName(browser);

        // `__BROWSER__` lets esbuild drop the other browsers' code
        const scripts = esbuild.addBuild(b, .{
            .name = b.fmt("{s}_scripts", .{name}),
            .config = .{
                .entrypoints = &.{
                    b.path("extension/background.ts"),
                    b.path("extension/content.ts"),
                    b.path("extension/page.ts"),
                    b.path("extension/devtools.ts"),
                },
                .platform = .browser,
                .format = .iife,
                .target = &.{switch (browser) {
                    .chromium => "chrome111",
                    .firefox => "firefox140",
                    .safari => "safari16",
                }},
                .minify = is_release,
                .define = &.{.{ .key = "__BROWSER__", .value = b.fmt("\"{s}\"", .{name}) }},
            },
        });

        const files = b.addWriteFiles();
        _ = files.addCopyDirectory(pages_dir, "pages", .{});
        _ = files.addCopyDirectory(scripts.dir, "scripts", .{ .include_extensions = &.{".js"} });
        _ = files.add("devtools.html", manifest.devtools_html);
        _ = files.add("manifest.json", try manifest.render(b.allocator, browser, zon.version));

        const step = b.step(name, b.fmt("Build {s} extension", .{name}));
        step.dependOn(&b.addInstallDirectory(.{
            .source_dir = files.getDirectory(),
            .install_dir = .prefix,
            .install_subdir = name,
        }).step);
        extension_step.dependOn(step);

        if (browser == .safari) {
            if (b.graph.host.result.os.tag == .macos) addSafariApp(b, step, files.getDirectory());
            continue;
        }

        const zip = b.addSystemCommand(&.{ "zip", "-q", "-r", "-X" });
        zip.setCwd(files.getDirectory());
        zip.has_side_effects = true;
        const zip_output = zip.addOutputFileArg2(b.fmt("ziex-devtools-{s}.zip", .{name}), .{});
        zip.addArg(".");
        step.dependOn(&b.addInstallFile(zip_output, b.fmt("ziex-devtools-{s}.zip", .{name})).step);
    }
}

/// Builds the ad-hoc signed Safari container app with swiftc, no Xcode project needed.
fn addSafariApp(b: *std.Build, step: *std.Build.Step, extension_dir: std.Build.LazyPath) void {
    const app = manifest.safari_app_name ++ ".app";
    const appex = app ++ "/Contents/PlugIns/" ++ manifest.safari_extension_name ++ ".appex";

    const bundle = b.addWriteFiles();
    _ = bundle.addCopyFile(swiftBinary(b, "SAFARI_APP"), app ++ "/Contents/MacOS/" ++ manifest.safari_app_name);
    _ = bundle.add(app ++ "/Contents/Info.plist", manifest.safariAppPlist(b.allocator, zon.version) catch @panic("OOM"));
    _ = bundle.addCopyFile(swiftBinary(b, "SAFARI_EXTENSION"), appex ++ "/Contents/MacOS/" ++ manifest.safari_extension_name);
    _ = bundle.add(appex ++ "/Contents/Info.plist", manifest.safariExtensionPlist(b.allocator, zon.version) catch @panic("OOM"));
    _ = bundle.addCopyDirectory(extension_dir, appex ++ "/Contents/Resources", .{});
    const entitlements = bundle.add("entitlements.plist", manifest.safari_entitlements);

    // Sign a copy, the extension before the app that contains it
    const sign = b.addSystemCommand(&.{
        "sh", "-c",
        \\set -e
        \\app="$3/$(basename "$1")"
        \\ditto "$1" "$app"
        \\sign() { out=$(codesign --force --sign - --entitlements "$2" "$1" 2>&1) || { echo "$out" >&2; exit 1; }; }
        \\sign "$app/Contents/PlugIns/"*.appex "$2"
        \\sign "$app" "$2"
        ,
        "sh",
    });
    sign.addDirectoryArg2(bundle.getDirectory().path(b, app), .{});
    sign.addFileArg(entitlements);
    const signed = sign.addOutputDirectoryArg2("signed", .{}).path(b, app);

    step.dependOn(&b.addInstallDirectory(.{ .source_dir = signed, .install_dir = .prefix, .install_subdir = app }).step);

    // ditto keeps the bundle's permissions and signature intact
    const zip = b.addSystemCommand(&.{ "ditto", "-c", "-k", "--keepParent" });
    zip.addDirectoryArg2(signed, .{});
    step.dependOn(&b.addInstallFile(zip.addOutputFileArg2("ziex-devtools-safari.zip", .{}), "ziex-devtools-safari.zip").step);
}

/// Universal (arm64 + x86_64) build of extension/safari.swift with `define` set.
fn swiftBinary(b: *std.Build, comptime define: []const u8) std.Build.LazyPath {
    const lipo = b.addSystemCommand(&.{ "lipo", "-create" });
    for ([_][]const u8{ "arm64", "x86_64" }) |arch| {
        const swiftc = b.addSystemCommand(&.{ "xcrun", "swiftc", "-O", "-parse-as-library", "-D", define, "-target", b.fmt("{s}-apple-macos12", .{arch}) });
        if (std.mem.eql(u8, define, "SAFARI_EXTENSION")) {
            swiftc.addArgs(&.{ "-application-extension", "-Xlinker", "-e", "-Xlinker", "_NSExtensionMain" });
        }
        swiftc.addFileArg(b.path("extension/safari.swift"));
        swiftc.addArg("-o");
        lipo.addFileArg(swiftc.addOutputFileArg2(arch, .{}));
    }
    lipo.addArg("-output");
    return lipo.addOutputFileArg2(define, .{});
}
