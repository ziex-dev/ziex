const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const wasm = target.result.cpu.arch.isWasm();
    const system_default = b.option(bool, "system", "Link the system's SQLite unless -fno-sys=sqlite3 is given");
    // wasm has no system SQLite, and may be built along with a native app that uses it.
    const system = !wasm and b.systemIntegrationOption("sqlite3", .{ .default = system_default });

    // Translated ahead of time, so apps don't need translate-c: `zig build gen -- sqlite`
    const c = b.createModule(.{
        .root_source_file = b.path("src/c.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (system) {
        c.linkSystemLibrary("sqlite3", .{});
    } else {
        const upstream = b.dependency("sqlite", .{});
        b.addNamedLazyPath("sqlite3.h", upstream.path("sqlite3.h"));
        const lib = b.addLibrary(.{
            .name = "sqlite3",
            .linkage = .static,
            // For libc's headers.
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        lib.root_module.addIncludePath(upstream.path("."));

        // Browser: no libc or OS layer. Headers are stubs; zx supplies the VFS.
        const browser = wasm and target.result.os.tag == .freestanding;
        if (browser) {
            lib.root_module.addIncludePath(b.path("wasm/include"));
            c.addObjectFile(b.dependency("wasm_libc", .{ .target = target, .optimize = optimize }).artifact("c").getEmittedBin());
        }

        lib.root_module.addCSourceFile(.{
            .file = upstream.path("sqlite3.c"),
            .flags = if (browser) &[_][]const u8{
                "-std=c99",
                // No OS layer: the VFS is zx's (Db/Sqlite/web.zig), registered from `sqlite3_os_init`.
                "-DSQLITE_OS_OTHER=1",
                "-DSQLITE_THREADSAFE=0",
                "-DSQLITE_OMIT_LOCALTIME=1",
                "-DSQLITE_DEFAULT_MEMSTATUS=0",
                "-DSQLITE_DQS=0",
                "-DSQLITE_TEMP_STORE=3",
                "-DSQLITE_ENABLE_API_ARMOR=1",
                "-DSQLITE_OMIT_DEPRECATED=1",
                "-DSQLITE_OMIT_LOAD_EXTENSION=1",
                "-DSQLITE_OMIT_PROGRESS_CALLBACK=1",
                "-DSQLITE_OMIT_SHARED_CACHE",
                "-DSQLITE_OMIT_TRACE=1",
                "-DSQLITE_OMIT_UTF16=1",
            } else &[_][]const u8{
                "-std=c99",
                "-DSQLITE_DQS=0",
                "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
                "-DSQLITE_USE_ALLOCA=1",
                "-DSQLITE_THREADSAFE=1",
                "-DSQLITE_TEMP_STORE=3",
                "-DSQLITE_ENABLE_API_ARMOR=1",
                "-DSQLITE_ENABLE_UNLOCK_NOTIFY",
                "-DSQLITE_DEFAULT_FILE_PERMISSIONS=0600",
                "-DSQLITE_OMIT_DEPRECATED=1",
                "-DSQLITE_OMIT_LOAD_EXTENSION=1",
                "-DSQLITE_OMIT_PROGRESS_CALLBACK=1",
                "-DSQLITE_OMIT_SHARED_CACHE",
                "-DSQLITE_OMIT_TRACE=1",
                "-DSQLITE_OMIT_UTF16=1",
                "-DHAVE_USLEEP=0",
            },
        });
        c.linkLibrary(lib);
    }

    const sqlite = b.addModule("sqlite", .{
        .root_source_file = b.path("src/sqlite.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "c", .module = c }},
    });

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = sqlite })).step);
}
