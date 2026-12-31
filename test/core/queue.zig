const std = @import("std");
const zx = @import("zx");

const Queue = zx.Queue;
const io = std.testing.io;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const jobs = struct {
    pub const options: Queue.Options = .{ .retries = 2, .backoff = .fromMilliseconds(1) };

    const Order = struct { id: u64, items: []const []const u8, kind: enum { gift, plain } = .plain };

    pub var seen: std.ArrayList([]const u8) = .empty;
    var mutex: std.Io.Mutex = .init;
    pub var attempts: std.atomic.Value(u32) = .init(0);
    pub var started: std.Io.Event = .unset;

    pub fn ship(job: Queue.Job, job_io: std.Io, order: Order, arena: std.mem.Allocator, note: ?[]const u8) !void {
        const line = try gpa.print("{d} {d} {s} {t} {?s} {d}", .{ job.attempt, order.id, order.items[0], order.kind, note, (try arena.alloc(u8, 3)).len });
        try mutex.lock(job_io);
        defer mutex.unlock(job_io);
        try seen.append(gpa, line);
    }

    pub fn flaky(succeed_on: u32) !void {
        if (attempts.fetchAdd(1, .monotonic) + 1 < succeed_on) return error.Nope;
    }

    pub fn hangs(job_io: std.Io) !void {
        started.set(job_io);
        try job_io.sleep(.fromSeconds(600), .awake);
    }

    pub fn helper(x: u32) u32 {
        return x;
    }

    fn reset() void {
        for (seen.items) |line| gpa.free(line);
        seen.clearAndFree(gpa);
        attempts.store(0, .monotonic);
        started = .unset;
    }
};

const queues = struct {
    pub const all = jobs;
};

const emails = Queue.of(jobs);

fn execute(a: std.mem.Allocator, job_io: std.Io, id: []const u8, attempt: u32, body: []const u8) Queue.jobs.Outcome {
    return Queue.jobs.execute(queues, a, job_io, id, attempt, body);
}

fn use(q: Queue) Queue {
    defer zx.queue = q;
    return zx.queue;
}

fn waitFor(context: anytype, comptime done: fn (@TypeOf(context)) anyerror!bool) !void {
    for (0..1000) |_| {
        if (try done(context)) return;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

test "queue > defaults to failing" {
    try std.testing.expectError(error.Unavailable, emails.send(io, jobs.flaky, .{1}, .{}));
}

test "queue > a job gets its arguments back, and what the queue supplies" {
    defer jobs.reset();
    var memory: Queue.Memory = .init(gpa);
    defer memory.deinit();
    const before = use(memory.queue());
    defer zx.queue = before;

    try emails.send(io, jobs.ship, .{ .{ .id = std.math.maxInt(u64), .items = &.{"tea \"x\"\n"}, .kind = .gift }, null }, .{ .delay = .fromSeconds(60) });
    try emails.send(io, jobs.ship, .{ .{ .id = 2, .items = &.{"\xff\x00"} }, "note" }, .{});
    try expectEqual(2, memory.count(io));
    try memory.run(queues, io);
    try expectEqual(0, memory.count(io));
    try expectEqual(2, jobs.seen.items.len);
    try expectEqualStrings("1 2 \xff\x00 plain note 3", jobs.seen.items[0]);
    try expectEqualStrings("1 18446744073709551615 tea \"x\"\n gift null 3", jobs.seen.items[1]);
}

test "queue > Memory.run returns a job's error" {
    defer jobs.reset();
    var memory: Queue.Memory = .init(gpa);
    defer memory.deinit();
    const before = use(memory.queue());
    defer zx.queue = before;
    try emails.send(io, jobs.flaky, .{9}, .{});
    try std.testing.expectError(error.Nope, memory.run(queues, io));
}

test "queue > a body past Cloudflare's limit is refused" {
    var memory: Queue.Memory = .init(gpa);
    defer memory.deinit();
    const before = use(memory.queue());
    defer zx.queue = before;
    const big = try gpa.alloc(u8, Queue.max_body_len);
    defer gpa.free(big);
    @memset(big, 'a');
    try std.testing.expectError(error.TooLarge, emails.send(io, jobs.ship, .{ .{ .id = 1, .items = &.{big} }, null }, .{}));
}

test "queue > unknown jobs and unreadable bodies are tried again" {
    const bodies = [_][]const u8{
        "not json",
        "{\"queue\":\"gone\",\"job\":\"x\",\"args\":[]}",
        "{\"queue\":\"" ++ @typeName(jobs) ++ "\",\"job\":\"helper\",\"args\":[1]}",
        "{\"queue\":\"" ++ @typeName(jobs) ++ "\",\"job\":\"flaky\",\"args\":[\"x\"]}",
    };
    const level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = level;
    for (bodies) |body| try expect(execute(gpa, io, "id", 1, body) == .failed);
}

test "queue > backoff doubles up to an hour" {
    const options: Queue.Options = .{};
    try expectEqual(10, options.delayAfter(1).toSeconds());
    try expectEqual(40, options.delayAfter(3).toSeconds());
    try expectEqual(3600, options.delayAfter(std.math.maxInt(u32)).toSeconds());
}

test "queue > Cloudflare's send arguments" {
    const plain = try Queue.Wasm.encodeArgs(gpa, .{ .body = "{\"a\":1}" });
    defer gpa.free(plain);
    try expectEqualStrings("[\"{\\\"a\\\":1}\",{\"contentType\":\"text\"}]", plain);
    const delayed = try Queue.Wasm.encodeArgs(gpa, .{ .body = "x", .delay = .fromMilliseconds(1500) });
    defer gpa.free(delayed);
    try expectEqualStrings("[\"x\",{\"contentType\":\"text\",\"delaySeconds\":2}]", delayed);
    try std.testing.expectError(error.DelayTooLong, Queue.Wasm.encodeArgs(gpa, .{ .body = "x", .delay = .fromSeconds(86401) }));
}

const Stores = struct {
    memory: Queue.Memory,
    db: Queue.Db,

    fn init(s: *Stores) !void {
        s.memory = .init(gpa);
        s.db = try .init(gpa, try zx.Db.open(gpa, io, try .parse("sqlite::memory:"), .{}), "my_jobs");
    }

    fn deinit(s: *Stores) void {
        s.memory.deinit();
        s.db.db.deinit();
        s.db.deinit();
    }

    fn each(s: *Stores) [2]Queue {
        return .{ s.memory.queue(), s.db.queue() };
    }

    fn left(s: *Stores, queue: Queue) !i64 {
        if (queue.userdata == @as(?*anyopaque, &s.memory)) return @intCast(s.memory.count(io));
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        return (try s.db.db.get(arena.allocator(), "SELECT count(*) AS n FROM my_jobs WHERE dead = 0", .{})).?.int("n");
    }
};

const Waiting = struct { stores: *Stores, queue: Queue };

fn isEmpty(w: Waiting) !bool {
    return try w.stores.left(w.queue) == 0;
}

test "runner > runs jobs, retries failures and gives up" {
    var stores: Stores = undefined;
    try stores.init();
    defer stores.deinit();
    for (stores.each()) |queue| {
        defer jobs.reset();
        const before = use(queue);
        defer zx.queue = before;
        var runner: Queue.Runner = .{ .gpa = gpa, .io = io, .queue = &zx.queue, .execute = &execute };
        runner.start();
        defer runner.stop();

        for (0..20) |i| try emails.send(io, jobs.ship, .{ .{ .id = i, .items = &.{"tea"} }, null }, .{});
        try waitFor(Waiting{ .stores = &stores, .queue = queue }, isEmpty);
        try expectEqual(20, jobs.seen.items.len);

        try emails.send(io, jobs.flaky, .{3}, .{});
        try waitFor(Waiting{ .stores = &stores, .queue = queue }, isEmpty);
        try expectEqual(3, jobs.attempts.load(.monotonic));

        jobs.attempts.store(0, .monotonic);
        try emails.send(io, jobs.flaky, .{99}, .{});
        try waitFor(Waiting{ .stores = &stores, .queue = queue }, isEmpty);
        try expectEqual(3, jobs.attempts.load(.monotonic));
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const dead = (try stores.db.db.get(arena.allocator(), "SELECT error, attempts FROM my_jobs WHERE dead = 1", .{})).?;
    try expectEqualStrings("Nope", dead.text("error"));
    try expectEqual(3, dead.int("attempts"));
}

test "runner > a stopped job is kept, and its attempt isn't counted" {
    var stores: Stores = undefined;
    try stores.init();
    defer stores.deinit();
    for (stores.each()) |queue| {
        defer jobs.reset();
        const before = use(queue);
        defer zx.queue = before;
        var runner: Queue.Runner = .{ .gpa = gpa, .io = io, .queue = &zx.queue, .execute = &execute };
        runner.start();
        try emails.send(io, jobs.hangs, .{}, .{});
        try jobs.started.wait(io);
        runner.stop();

        try expectEqual(1, try stores.left(queue));
        const claim = try queue.vtable.store.?.claim(queue.userdata, gpa, io, std.math.maxInt(i64) - 1, std.math.maxInt(i64));
        defer claim.job.deinit(gpa);
        try expectEqual(1, claim.job.attempt);
    }
}

test "stores > a claimed job is out until its lease ends, and only its holder settles it" {
    var stores: Stores = undefined;
    try stores.init();
    defer stores.deinit();
    for (stores.each()) |queue| {
        try queue.send(io, .{ .body = "x" });
        const now = Queue.dueAt(io, .zero);
        const store = queue.vtable.store.?;
        const data = queue.userdata;

        const first = (try store.claim(data, gpa, io, now, now + 1000)).job;
        defer first.deinit(gpa);
        try expectEqual(now + 1000, (try store.claim(data, gpa, io, now, now + 1000)).none.?);

        const second = (try store.claim(data, gpa, io, now + 1000, now + 2000)).job;
        defer second.deinit(gpa);
        try expectEqualStrings(first.id, second.id);
        try expectEqual(2, second.attempt);
        try expectEqual(false, try store.renew(data, io, first, now + 9000));
        try store.remove(data, io, first);
        try expectEqual(1, try stores.left(queue));
        try store.remove(data, io, second);
        try expectEqual(0, try stores.left(queue));
    }
}

test "runner > leaves a queue without a store to its platform" {
    var queue = Queue.Wasm.unbound;
    var runner: Queue.Runner = .{ .gpa = gpa, .io = io, .queue = &queue, .execute = &execute };
    runner.start();
    defer runner.stop();
    try expect(runner.task == null and queue.wake == null);
}

test "queue > SQL per database" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const Sql = @FieldType(Queue.Db, "sql");
    const sqlite: Sql = try .init(arena.allocator(), .sqlite, "my_jobs");
    try expectEqual(2, sqlite.create.len);
    try expect(std.mem.startsWith(u8, sqlite.create[1], "CREATE INDEX IF NOT EXISTS my_jobs_due ON my_jobs"));
    const mysql: Sql = try .init(arena.allocator(), .mysql, "my_jobs");
    try expectEqual(1, mysql.create.len);
    try expect(std.mem.find(u8, mysql.create[0], "INDEX my_jobs_due (dead, run_at)") != null);
}

fn openUrl(url: []const u8, own: []const Queue.Driver) !Queue {
    return Queue.open(gpa, io, try .parse(url), own);
}

test "queue > opens by URL" {
    const before_db = zx.db;
    defer zx.db = before_db;
    zx.db = .failing;
    try std.testing.expectError(error.DatabaseNotEnabled, openUrl("db:my_jobs", &.{}));

    zx.db = try zx.Db.open(gpa, io, try .parse("sqlite::memory:"), .{});
    defer zx.db.deinit();
    for ([_][]const u8{ "memory:", "db:my_jobs" }) |url| {
        const queue = try openUrl(url, &.{});
        defer queue.deinit();
        try queue.send(io, .{ .body = "x" });
        const claim = try queue.vtable.store.?.claim(queue.userdata, gpa, io, std.math.maxInt(i64) - 1, std.math.maxInt(i64));
        defer claim.job.deinit(gpa);
        try expectEqualStrings("x", claim.job.body);
    }

    for ([_][]const u8{ "db:", "db:my-jobs", "db:1jobs", "db:a%20b", "db:" ++ @as([60]u8, @splat('a')) }) |url| {
        try std.testing.expectError(error.InvalidTableName, openUrl(url, &.{}));
    }
    for ([_][]const u8{ "memory:x", "db://jobs", "db:jobs?x=1" }) |url| {
        try std.testing.expectError(error.InvalidUrl, openUrl(url, &.{}));
    }
    for ([_][]const u8{ "binding://JOBS", "redis://localhost" }) |url| {
        try std.testing.expectError(error.UnsupportedScheme, openUrl(url, &.{}));
    }
}

test "queue > a binding's name" {
    const queue = try Queue.Wasm.driver.open(gpa, io, try .parse("binding://JOBS"));
    defer queue.deinit();
    const wasm: *Queue.Wasm = @ptrCast(@alignCast(queue.userdata));
    try expectEqualStrings("JOBS", wasm.binding);
    try std.testing.expectError(error.InvalidUrl, Queue.Wasm.driver.open(gpa, io, try .parse("binding:JOBS")));
}

const Redis = struct {
    var host: [32]u8 = undefined;

    pub const driver: Queue.Driver = .{ .scheme = "redis", .open = &open };

    fn open(_: std.mem.Allocator, _: std.Io, uri: std.Uri) !Queue {
        _ = try std.fmt.bufPrint(&host, "{f}:{d}", .{ std.fmt.alt(uri.host.?, .formatRaw), uri.port.? });
        return .failing;
    }
};

test "queue > a driver of the app's own" {
    const queue = try openUrl("redis://localhost:6379", &.{Redis.driver});
    defer queue.deinit();
    try expect(std.mem.startsWith(u8, &Redis.host, "localhost:6379"));
}
