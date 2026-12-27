const std = @import("std");
const ziex = @import("ziex");

const Grammar = enum { zx, css, html, json, javascript, sql };

// `editor_core` edits text, `editor` shows it in a browser, and `syntax` highlights it with
// tree-sitter for the `grammars` asked for. `syntax` links C, so give it a Web Worker of its own.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const grammars = b.option([]const Grammar, "grammars", "Languages the `syntax` module highlights") orelse if (b.package.isRoot()) std.enums.values(Grammar) else &[_]Grammar{};
    const test_step = b.step("test", "Run the editor's and the LSP client's tests");

    // Built for whoever imports it, as a page's module is for the server and the browser both.
    const lsp_kit = b.dependency("lsp_kit", .{});
    for ([_][]const u8{ "lsp", "lsp-types", "lsp-parser" }) |name| {
        lsp_kit.module(name).resolved_target = null;
        lsp_kit.module(name).optimize = null;
    }
    const lsp: std.Build.Module.Import = .{ .name = "lsp", .module = lsp_kit.module("lsp") };
    const lsp_client = b.addModule("lsp_client", .{ .root_source_file = b.path("lsp-client/root.zig"), .imports = &.{lsp} });
    const core = b.addModule("editor_core", .{ .root_source_file = b.path("editor/core/root.zig") });
    // An app sets its own `zx` on `editor` and `ui`, so there is only one.
    const editor = b.addModule("editor", .{
        .root_source_file = b.path("editor/view/root.zig"),
        .imports = &.{ .{ .name = "core", .module = core }, .{ .name = "lsp_client", .module = lsp_client } },
    });

    // On its own, so a build tool can tokenize SQL without the components.
    const sql_token = b.addModule("sql_token", .{ .root_source_file = b.path("component/studio/token.zig") });

    const tzx = ziex.addTranslateZx(b, .{
        .root_source_file = b.path("component/root.zx"),
    });
    const ui_mod = tzx.addModule("ui");
    ui_mod.addImport("sql_token", sql_token);
    ui_mod.addImport("editor", editor);

    // Styles for `ui.studio`, in this order; apps serve them themselves.
    b.addNamedLazyPath("editor.css", b.path("editor/view/editor.css"));
    b.addNamedLazyPath("studio.css", b.path("component/studio/studio.css"));

    // `pure.zig` is the parts of the view that don't need a browser.
    for ([_]struct { []const u8, []const u8, []const std.Build.Module.Import }{
        .{ "lsp-client", "lsp-client/root.zig", &.{lsp} },
        .{ "core", "editor/core/root.zig", &.{} },
        .{ "view", "editor/view/pure.zig", &.{.{ .name = "core", .module = core }} },
    }) |t| {
        const tests = b.addTest(.{ .name = t[0], .root_module = b.createModule(.{
            .root_source_file = b.path(t[1]),
            .target = target,
            .optimize = optimize,
            .imports = t[2],
        }) });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    if (grammars.len == 0) return;
    const syntax = b.addModule("syntax", .{
        .root_source_file = b.path("editor/syntax/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "core", .module = core }},
    });
    // Fetches them all at once.
    b.declareDependency("tree_sitter");
    for (grammars) |g| b.declareDependency(b.fmt("tree_sitter_{t}", .{g}));
    const ts = b.dependency("tree_sitter", .{ .target = target, .optimize = optimize });
    syntax.addImport("tree_sitter", ts.module("tree_sitter"));
    // For the types of its private headers; the options must match those zig-tree-sitter asks for.
    const ts_src = ts.package.install_tls.step.owner.dependency("tree_sitter", .{
        .target = target,
        .optimize = optimize,
        .amalgamated = true,
        .@"build-shared" = false,
        .@"enable-wasm" = false,
    }).path("lib");
    addGrammars(b, syntax, ts_src, target, optimize, grammars);

    const syntax_tests = b.addTest(.{ .name = "syntax", .root_module = syntax });
    test_step.dependOn(&b.addRunArtifact(syntax_tests).step);
}

// The parsers, and their queries: parsed here, as that takes longer than the rest of loading a grammar.
fn addGrammars(b: *std.Build, syntax: *std.Build.Module, ts_src: std.Build.LazyPath, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, grammars: []const Grammar) void {
    const files = b.addWriteFiles();
    var root: std.ArrayList(u8) = .empty;
    const precompile = b.createModule(.{ .root_source_file = b.path("editor/syntax/precompile.zig"), .target = b.graph.host, .optimize = .debug, .link_libc = true });
    for (grammars) |g| {
        const name = @tagName(g);
        const dep = b.dependency(b.fmt("tree_sitter_{s}", .{name}), .{});
        const scanner = g != .zx and g != .json;
        const highlights: []const []const u8 = if (g == .javascript) &.{ "highlights", "highlights-jsx", "highlights-params" } else &.{"highlights"};
        const injections: []const []const u8 = if (g == .zx or g == .html) &.{"injections"} else &.{};

        syntax.linkLibrary(addParser(b, name, dep, scanner, target, optimize));
        precompile.linkLibrary(addParser(b, name, dep, scanner, b.graph.host, .debug));

        root.print(b.allocator, "pub const {s} = struct {{\n", .{name}) catch @panic("OOM");
        for ([_][]const u8{ "highlights", "injections" }, [_][]const []const u8{ highlights, injections }) |decl, list| {
            root.print(b.allocator, "    pub const {s} = \"\"", .{decl}) catch @panic("OOM");
            for (list) |q| {
                const path = b.fmt("{s}/{s}.scm", .{ name, q });
                _ = files.addCopyFile(dep.path(b.fmt("queries/{s}.scm", .{q})), path);
                root.print(b.allocator, " ++ @embedFile(\"{s}\") ++ \"\\n\"", .{path}) catch @panic("OOM");
            }
            root.appendSlice(b.allocator, ";\n") catch @panic("OOM");
        }
        root.appendSlice(b.allocator, "};\n") catch @panic("OOM");
    }
    const queries = b.createModule(.{ .root_source_file = files.add("queries.zig", root.items) });
    syntax.addImport("queries", queries);

    precompile.addImport("queries", queries);
    precompile.addAnonymousImport("query.c", .{ .root_source_file = ts_src.path(b, "src/query.c") });
    addTsHeaders(b, precompile, ts_src);
    precompile.addCSourceFile(.{ .file = b.path("editor/syntax/precompile.c"), .flags = &.{"-std=gnu11"} });
    const run = b.addRunArtifact(b.addExecutable(.{ .name = "precompile-queries", .root_module = precompile }));
    const compiled = b.addLibrary(.{
        .name = "tree-sitter-queries",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    addTsHeaders(b, compiled.root_module, ts_src);
    compiled.root_module.addCSourceFile(.{ .file = run.addOutputFileArg("queries.c"), .flags = &.{"-std=c11"} });
    syntax.linkLibrary(compiled);
}

// A library of its own, as each grammar comes with its own tree_sitter/parser.h.
fn addParser(b: *std.Build, name: []const u8, dep: *std.Build.Dependency, scanner: bool, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Step.Compile {
    const parser = b.addLibrary(.{
        .name = b.fmt("tree-sitter-{s}", .{name}),
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    parser.root_module.addIncludePath(dep.path("src"));
    parser.root_module.addCSourceFile(.{ .file = dep.path("src/parser.c"), .flags = &.{"-std=c11"} });
    if (scanner) parser.root_module.addCSourceFile(.{ .file = dep.path("src/scanner.c"), .flags = &.{"-std=c11"} });
    return parser;
}

// As its own build sets them.
fn addTsHeaders(b: *std.Build, mod: *std.Build.Module, ts_src: std.Build.LazyPath) void {
    for ([_][]const u8{ "include", "src", "src/wasm" }) |dir| mod.addIncludePath(ts_src.path(b, dir));
    mod.addCMacro("_POSIX_C_SOURCE", "200112L");
    for ([_][]const u8{ "_DEFAULT_SOURCE", "_BSD_SOURCE", "_DARWIN_C_SOURCE" }) |macro| mod.addCMacro(macro, "");
}
