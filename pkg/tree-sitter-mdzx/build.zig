const std = @import("std");

// For `kit.init`: the blocks, and the text inside them. Embedded Zig also needs `tree_sitter_zx.language`.
pub fn languages(b: *std.Build, comptime Language: type) [2]Language {
    const package = @import("package.zig").dependencyFromBuildZig(b, @This(), .{});
    const inline_dir = "tree-sitter-mdzx-inline/";
    return .{
        .{
            .name = "mdzx",
            .grammar = .{
                .src = package.path("src"),
                .highlights = b.allocator.dupe(std.Build.LazyPath, &.{ package.path("queries/highlights.scm"), package.path("kit.scm") }) catch @panic("OOM"),
                .injections = b.allocator.dupe(std.Build.LazyPath, &.{package.path("queries/injections.scm")}) catch @panic("OOM"),
            },
        },
        .{
            .name = "mdzx_inline",
            .grammar = .{
                .src = package.path(inline_dir ++ "src"),
                .highlights = b.allocator.dupe(std.Build.LazyPath, &.{package.path(inline_dir ++ "queries/highlights.scm")}) catch @panic("OOM"),
            },
        },
    };
}

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const shared = b.option(bool, "build-shared", "Build a shared library") orelse true;
    const reuse_alloc = b.option(bool, "reuse-allocator", "Reuse the library allocator") orelse false;

    const library_name = "tree_sitter_mdzx";

    const lib: *std.Build.Step.Compile = b.addLibrary(.{
        .name = library_name,
        .linkage = if (shared) .dynamic else .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .pic = if (shared) true else null,
        }),
    });

    lib.root_module.addCSourceFile(.{
        .file = b.path("src/parser.c"),
        .flags = &.{"-std=c11"},
    });
    if (fileExists(b, "src/scanner.c")) {
        lib.root_module.addCSourceFile(.{
            .file = b.path("src/scanner.c"),
            .flags = &.{"-std=c11"},
        });
    }

    lib.root_module.addCSourceFile(.{
        .file = b.path("tree-sitter-mdzx-inline/src/parser.c"),
        .flags = &.{"-std=c11"},
    });
    if (fileExists(b, "tree-sitter-mdzx-inline/src/scanner.c")) {
        lib.root_module.addCSourceFile(.{
            .file = b.path("tree-sitter-mdzx-inline/src/scanner.c"),
            .flags = &.{"-std=c11"},
        });
    }

    if (reuse_alloc) {
        lib.root_module.addCMacro("TREE_SITTER_REUSE_ALLOCATOR", "");
    }
    if (optimize == .debug) {
        lib.root_module.addCMacro("TREE_SITTER_DEBUG", "");
    }

    lib.root_module.addIncludePath(b.path("src"));
    lib.root_module.addIncludePath(b.path("tree-sitter-mdzx-inline/src"));

    b.installArtifact(lib);
    b.installFile("src/node-types.json", "node-types.json");
    if (fileExists(b, "tree-sitter-mdzx-inline/src/node-types.json")) {
        b.installFile("tree-sitter-mdzx-inline/src/node-types.json", "node-types-inline.json");
    }

    if (fileExists(b, "queries")) {
        b.installDirectory(.{
            .source_dir = b.path("queries"),
            .install_dir = .prefix,
            .install_subdir = "queries",
            .include_extensions = &.{"scm"},
        });
    }

    const module = b.addModule(library_name, .{
        .root_source_file = b.path("bindings/zig/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.linkLibrary(lib);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("bindings/zig/test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    tests.root_module.addImport(library_name, module);

    if (!b.package.isRoot()) return;
    if (b.dependencyStep(&tests.step, "tree_sitter", .{})) |dep| tests.root_module.addImport("tree_sitter", dep.module("tree_sitter"));

    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}

inline fn fileExists(b: *std.Build, filename: []const u8) bool {
    const dir = b.root().root_dir.handle;
    dir.access(b.graph.io, filename, .{}) catch return false;
    return true;
}
