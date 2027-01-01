const std = @import("std");

/// `c` and `c++`: a libc and libc++ for freestanding wasm, from the Zig in use. Link their
/// emitted archives by path: as steps, they would have the wasm link Zig's libc too.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    if (!target.result.cpu.arch.isWasm()) return;

    // Zig's own libc. It exports its functions for musl targets only. These modules make no
    // syscalls, so the object works anywhere.
    const zigc_root = b.addWriteFiles();
    _ = zigc_root.addCopyDirectory(b.graph.path(.zig_lib, "c"), "c", .{});
    const zigc = b.addObject(.{
        .name = "zigc",
        .root_module = b.createModule(.{
            .root_source_file = zigc_root.addCopyFile(b.path("src/zigc.zig"), "c.zig"),
            .target = retarget(b, target, .linux, .musl),
            .optimize = optimize,
            .single_threaded = true,
            // Without it zigc leaves out malloc, which sets errno.
            .link_libc = true,
        }),
    });
    const c = b.addLibrary(.{
        .name = "c",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/libc.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
        }),
    });
    c.root_module.addObjectFile(zigc.getEmittedBin());
    b.installArtifact(c);

    // What libc++ keeps out of its headers and works without an OS. No exceptions, streams,
    // threads or files.
    const cpp = b.addLibrary(.{
        .name = "c++",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libcpp = true }),
    });
    const flags: []const []const u8 = &.{
        "-std=c++23",
        "-fno-exceptions",
        "-fvisibility=hidden",
        "-fvisibility-inlines-hidden",
        "-D_LIBCPP_BUILDING_LIBRARY",
        "-D_LIBCXXABI_BUILDING_LIBRARY",
        "-DLIBC_NAMESPACE=__llvm_libc_common_utils",
    };
    cpp.root_module.addIncludePath(b.graph.path(.zig_lib, "libcxx/src"));
    cpp.root_module.addIncludePath(b.graph.path(.zig_lib, "libcxx/libc"));
    cpp.root_module.addCSourceFiles(.{
        .root = b.graph.path(.zig_lib, "libcxx/src"),
        .files = &.{
            "algorithm.cpp", "any.cpp",         "bind.cpp",
            "charconv.cpp",  "functional.cpp",  "hash.cpp",
            "memory.cpp",    "new_handler.cpp", "new_helpers.cpp",
            "optional.cpp",  "stdexcept.cpp",   "string.cpp",
            "variant.cpp",   "vector.cpp",      "verbose_abort.cpp",
        },
        .flags = flags,
    });
    cpp.root_module.addCSourceFiles(.{
        .root = b.graph.path(.zig_lib, "libcxxabi/src"),
        .files = &.{
            "abort_message.cpp",     "cxa_virtual.cpp",
            "private_typeinfo.cpp",  "stdlib_exception.cpp",
            "stdlib_new_delete.cpp", "stdlib_stdexcept.cpp",
            "stdlib_typeinfo.cpp",
        },
        .flags = flags,
    });
    useHeaders(b, b.path("include"), cpp, target);
    b.installArtifact(cpp);
}

/// Compiles the C or C++ sources of `lib` for `target` against this libc's headers.
/// `include` is this package's `include` directory.
pub fn useHeaders(b: *std.Build, include: std.Build.LazyPath, lib: *std.Build.Step.Compile, target: std.Build.ResolvedTarget) void {
    const mod = lib.root_module;
    includeHeaders(b, include, mod);
    // How C code asks for no threads, files or setjmp.
    mod.addCMacro("__wasi__", "1");
    mod.single_threaded = true;
    if (mod.link_libcpp orelse false) {
        // Zig sets libc++ up, for musl, but has no libc to put under it.
        mod.resolved_target = retarget(b, target, .freestanding, .musl);
        lib.setLibCFile(noLibc(b));
        // Before libc++'s own headers, to replace some.
        mod.addIncludePath(include.path(b, "libcxx"));
    } else {
        mod.resolved_target = target;
        mod.link_libc = null;
    }
}

/// musl's headers, searched last so libc++'s can wrap them.
pub fn includeHeaders(b: *std.Build, include: std.Build.LazyPath, mod: *std.Build.Module) void {
    mod.addAfterIncludePath(include);
    mod.addAfterIncludePath(b.graph.path(.zig_lib, "libc/include/generic-musl"));
}

/// A libc installation with nothing in it.
pub fn noLibc(b: *std.Build) std.Build.LazyPath {
    return b.addWriteFiles().add("libc.txt",
        \\include_dir=/zx-no-libc
        \\sys_include_dir=/zx-no-libc
        \\crt_dir=/zx-no-libc
        \\msvc_lib_dir=
        \\kernel32_lib_dir=
        \\gcc_dir=
        \\darwin_sdk_dir=
        \\haiku_dir=
        \\
    );
}

fn retarget(b: *std.Build, target: std.Build.ResolvedTarget, os: std.Target.Os.Tag, abi: std.Target.Abi) std.Build.ResolvedTarget {
    var query = target.query;
    query.os_tag = os;
    query.abi = abi;
    return b.resolveTargetQuery(query);
}
