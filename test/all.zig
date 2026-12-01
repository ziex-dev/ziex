// `zig build test`: one run over every test binary and node package,
// `all [--zig=<zig>] [--node-reporter=<test/node.mjs>] [--node=<package dir>...] <test binary>...`.
//
// Zig runs only a test build's root-module tests, so build.zig makes one test binary per
// module (all with test/runner.zig). Each runs with `--report`: it lists its tests as they
// run and reports them on stdout, and this prints one summary for all of them. A package's
// `npm test` runs on node with test/node.mjs, which reports the same way; without node on
// PATH the packages are skipped.
const std = @import("std");

const slowest_count = 15;

const Test = struct {
    status: []const u8,
    ns: u64,
    scope: []const u8,
    name: []const u8,
};

const Counts = struct { pass: usize = 0, fail: usize = 0, skip: usize = 0, todo: usize = 0, leak: usize = 0, crashed: usize = 0 };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var binaries: std.ArrayList([]const u8) = .empty;
    var packages: std.ArrayList([]const u8) = .empty;
    var zig: ?[]const u8 = null;
    var reporter: ?[]const u8 = null;
    for ((try init.minimal.args.toSlice(arena))[1..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--zig=")) {
            zig = arg["--zig=".len..];
        } else if (std.mem.startsWith(u8, arg, "--node-reporter=")) {
            reporter = arg["--node-reporter=".len..];
        } else if (std.mem.startsWith(u8, arg, "--node=")) {
            try packages.append(arena, arg["--node=".len..]);
        } else try binaries.append(arena, arg);
    }

    var tests: std.ArrayList(Test) = .empty;
    var failed: std.ArrayList(Test) = .empty;
    var counts: Counts = .{};
    var skipped_packages: usize = 0;

    std.debug.print("\r\x1b[0K\x1b[1mRunning:\x1b[0m\n", .{});
    for (binaries.items) |bin| {
        var child = try std.process.spawn(io, .{
            .argv = &.{ bin, "--report", try arena.print("--scope={s}", .{std.fs.path.stem(bin)}) },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        try collect(arena, io, &child, std.fs.path.basename(bin), &tests, &failed, &counts);
    }

    if (packages.items.len > 0) {
        const reporter_path = try std.Io.Dir.cwd().realPathFileAlloc(io, reporter orelse return error.MissingNodeReporter, arena);
        const env = try nodeEnv(arena, init.environ_map, zig, reporter_path);
        for (packages.items) |dir| {
            const scope = std.fs.path.basename(dir);
            try env.put("ZX_TEST_SCOPE", scope);
            var child = std.process.spawn(io, .{
                .argv = &.{ "node", "--run", "test" },
                .cwd = .{ .path = dir },
                .environ_map = env,
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .inherit,
            }) catch |err| switch (err) {
                error.FileNotFound => {
                    skipped_packages = packages.items.len;
                    std.debug.print("\x1b[33m⚠ node is not on PATH; skipping the node tests\x1b[0m\n", .{});
                    break;
                },
                else => return err,
            };
            try collect(arena, io, &child, scope, &tests, &failed, &counts);
        }
    }

    var total_ns: u64 = 0;
    for (tests.items) |t| total_ns += t.ns;
    const total = tests.items.len;

    std.debug.print("\n\x1b[32m{d:<3} pass\x1b[0m\n", .{counts.pass});
    if (counts.fail > 0) std.debug.print("\x1b[31m{d:<3} fail\x1b[0m\n", .{counts.fail}) else std.debug.print("{d:<3} fail\n", .{counts.fail});
    if (counts.skip > 0) std.debug.print("\x1b[33m{d:<3} skipped\x1b[0m\n", .{counts.skip});
    if (counts.todo > 0) std.debug.print("\x1b[36m{d:<3} todo\x1b[0m\n", .{counts.todo});
    if (counts.leak > 0) std.debug.print("\x1b[31m{d:<3} leaked\x1b[0m\n", .{counts.leak});
    if (counts.crashed > 0) std.debug.print("\x1b[31m{d:<3} crashed\x1b[0m\n", .{counts.crashed});
    if (skipped_packages > 0) std.debug.print("\x1b[33m{d:<3} node packages skipped\x1b[0m\n", .{skipped_packages});
    std.debug.print("\x1b[90m{d} test{s} in {d} binaries, {d} node packages | {d:.2}ms total\x1b[0m\n", .{
        total,
        if (total != 1) "s" else "",
        binaries.items.len,
        packages.items.len - skipped_packages,
        @as(f64, @floatFromInt(total_ns)) / std.time.ns_per_ms,
    });

    if (total > 0) {
        std.mem.sort(Test, tests.items, {}, struct {
            fn slower(_: void, a: Test, b: Test) bool {
                return a.ns > b.ns;
            }
        }.slower);
        const n = @min(slowest_count, total);
        std.debug.print("\n\x1b[1mSlowest\x1b[0m \x1b[90m({d})\x1b[0m:\n", .{n});
        for (tests.items[0..n]) |t| std.debug.print("  {d:.2}ms\t\x1b[90m{s} > {s}\x1b[0m\n", .{ @as(f64, @floatFromInt(t.ns)) / std.time.ns_per_ms, t.scope, t.name });
    }
    if (failed.items.len > 0) {
        std.debug.print("\n\x1b[1mFailed\x1b[0m \x1b[90m({d})\x1b[0m:\n", .{failed.items.len});
        for (failed.items) |t| std.debug.print("\x1b[31m  ✗\x1b[0m {s} > {s}\n", .{ t.scope, t.name });
    }
    std.debug.print("\n", .{});
    std.process.exit(if (counts.fail == 0 and counts.leak == 0 and counts.crashed == 0) 0 else 1);
}

// Reads a `--report` run's results; a run that ends before its closing `leak` line crashed.
fn collect(
    arena: std.mem.Allocator,
    io: std.Io,
    child: *std.process.Child,
    name: []const u8,
    tests: *std.ArrayList(Test),
    failed: *std.ArrayList(Test),
    counts: *Counts,
) !void {
    var buf: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buf);
    const out = try reader.interface.allocRemaining(arena, .unlimited);
    const term = try child.wait(io);

    var finished = false;
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const status = fields.next() orelse continue;
        const n = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
        if (std.mem.eql(u8, status, "leak")) {
            counts.leak += n;
            finished = true;
            continue;
        }
        const t: Test = .{ .status = status, .ns = n, .scope = fields.next() orelse "", .name = fields.rest() };
        try tests.append(arena, t);
        if (std.mem.eql(u8, status, "pass")) {
            counts.pass += 1;
        } else if (std.mem.eql(u8, status, "fail")) {
            counts.fail += 1;
            try failed.append(arena, t);
        } else if (std.mem.eql(u8, status, "skip")) {
            counts.skip += 1;
        } else if (std.mem.eql(u8, status, "todo")) {
            counts.todo += 1;
        }
    }
    if (!finished) {
        counts.crashed += 1;
        std.debug.print("\x1b[31m✗ {s} did not finish ({any})\x1b[0m\n", .{ name, term });
    }
}

// The parent's environment, with `zig` first on PATH and test/node.mjs as the reporter.
fn nodeEnv(arena: std.mem.Allocator, parent: *const std.process.Environ.Map, zig: ?[]const u8, reporter: []const u8) !*std.process.Environ.Map {
    const env = try arena.create(std.process.Environ.Map);
    env.* = try parent.clone(arena);
    if (zig) |z| if (std.fs.path.dirname(z)) |dir| {
        const path = parent.get("PATH") orelse "";
        try env.put("PATH", try std.mem.concat(arena, u8, &.{ dir, &.{std.fs.path.delimiter}, path }));
    };
    // NODE_OPTIONS takes quoted values with `\` escapes, so the reporter goes as a file URL.
    var url: std.Io.Writer.Allocating = .init(arena);
    try url.writer.writeAll(if (std.mem.startsWith(u8, reporter, "/")) "file://" else "file:///");
    for (reporter) |c| switch (c) {
        '\\' => try url.writer.writeByte('/'),
        ' ', '"', '%' => try url.writer.print("%{X:0>2}", .{c}),
        else => try url.writer.writeByte(c),
    };
    var options: std.Io.Writer.Allocating = .init(arena);
    if (parent.get("NODE_OPTIONS")) |o| try options.writer.print("{s} ", .{o});
    try options.writer.print("--test-reporter=\"{s}\" --test-reporter-destination=stdout", .{url.written()});
    // TEST_FILTER, as test/runner.zig takes it: a substring of the test's name.
    if (parent.get("TEST_FILTER")) |f| {
        try options.writer.writeAll(" --test-name-pattern=\"");
        for (f) |c| {
            if (std.mem.indexOfScalar(u8, "\\^$.|?*+()[]{}/", c) != null) try options.writer.writeAll("\\\\");
            if (c == '"') try options.writer.writeByte('\\');
            try options.writer.writeByte(c);
        }
        try options.writer.writeByte('"');
    }
    try env.put("NODE_OPTIONS", options.written());
    return env;
}
