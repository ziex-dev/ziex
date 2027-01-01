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

fn claimOne(queue: Queue, now: i64, lease: i64) !?Queue.Claimed {
    var claimed: [1]Queue.Claimed = undefined;
    const claim = try queue.vtable.store.?.claim(queue.userdata, gpa, io, now, lease, &claimed);
    return if (claim.len == 1) claimed[0] else null;
}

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
        const claimed = (try claimOne(queue, std.math.maxInt(i64) - 1, std.math.maxInt(i64))).?;
        defer claimed.deinit(gpa);
        try expectEqual(1, claimed.attempt);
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

        const first = (try claimOne(queue, now, now + 1000)).?;
        defer first.deinit(gpa);
        var none: [1]Queue.Claimed = undefined;
        try expectEqual(Queue.Claim{ .next = now + 1000 }, try store.claim(data, gpa, io, now, now + 1000, &none));

        const second = (try claimOne(queue, now + 1000, now + 2000)).?;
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

test "stores > claims as many as fit, oldest first" {
    var stores: Stores = undefined;
    try stores.init();
    defer stores.deinit();
    for (stores.each()) |queue| {
        for ([_]i64{ 30, 10, 20, 9000 }) |s| {
            var body: [8]u8 = undefined;
            try queue.send(io, .{ .body = try std.fmt.bufPrint(&body, "{d}", .{s}), .delay = .fromSeconds(s) });
        }
        const now = Queue.dueAt(io, .fromSeconds(60));
        const store = queue.vtable.store.?;
        var claimed: [3]Queue.Claimed = undefined;

        try expectEqual(2, (try store.claim(queue.userdata, gpa, io, now, now + 99_000_000, claimed[0..2])).len);
        defer for (claimed[0..2]) |job| job.deinit(gpa);
        for (claimed[0..2]) |job| try expect(!std.mem.eql(u8, job.body, "30"));

        const rest = try store.claim(queue.userdata, gpa, io, now, now + 99_000_000, claimed[2..]);
        defer claimed[2].deinit(gpa);
        try expectEqual(1, rest.len);
        try expectEqualStrings("30", claimed[2].body);

        var more: [3]Queue.Claimed = undefined;
        const none = try store.claim(queue.userdata, gpa, io, now, now + 99_000_000, &more);
        try expectEqual(0, none.len);
        try expect(none.next.? > now and none.next.? < now + 9000_000);
    }
}

const Databases = struct {
    tmp: std.testing.TmpDir,

    fn init() Databases {
        return .{ .tmp = std.testing.tmpDir(.{}) };
    }

    fn deinit(d: *Databases) void {
        d.tmp.cleanup();
    }

    fn open(d: *Databases, backend: zx.Db.Backend) !?zx.Db {
        const url = switch (backend) {
            .sqlite => try gpa.print("sqlite:.zig-cache/tmp/{s}/jobs.db", .{&d.tmp.sub_path}),
            .postgres => std.testing.environ.getAlloc(gpa, "ZX_TEST_POSTGRES_URL") catch return null,
            .mysql => std.testing.environ.getAlloc(gpa, "ZX_TEST_MYSQL_URL") catch return null,
            .binding => unreachable,
        };
        defer gpa.free(url);
        const db = try zx.Db.open(gpa, io, try .parse(url), .{});
        for ([_][]const u8{ "tx_jobs", "tx_orders" }) |table| {
            var sql: [64]u8 = undefined;
            _ = try db.run(try std.fmt.bufPrint(&sql, "DROP TABLE IF EXISTS {s}", .{table}), .{});
        }
        _ = try db.run("CREATE TABLE tx_orders (id INTEGER)", .{});
        return db;
    }
};

const backends = [_]zx.Db.Backend{ .sqlite, .postgres, .mysql };

const Checkout = struct {
    fail: bool,

    fn place(order: Checkout, tx: zx.Db) !void {
        _ = try tx.run("INSERT INTO tx_orders (id) VALUES (1)", .{});
        try emails.send(io, jobs.flaky, .{1}, .{ .db = tx });
        if (order.fail) return error.Declined;
        try expectEqual(0, jobs.attempts.load(.monotonic));
    }
};

fn hasRun(_: void) !bool {
    return jobs.attempts.load(.monotonic) == 1;
}

test "queue > sends in a transaction" {
    var databases: Databases = .init();
    defer databases.deinit();
    for (backends) |backend| {
        defer jobs.reset();
        var db = try databases.open(backend) orelse continue;
        defer db.deinit();
        var jobs_db: Queue.Db = try .init(gpa, db, "tx_jobs");
        defer jobs_db.deinit();
        const before = use(jobs_db.queue());
        defer zx.queue = before;

        try std.testing.expectError(error.Declined, db.transaction(.{}, Checkout{ .fail = true }, Checkout.place));
        try expectEqual(null, try claimOne(zx.queue, std.math.maxInt(i64) - 1, std.math.maxInt(i64)));

        var runner: Queue.Runner = .{ .gpa = gpa, .io = io, .queue = &zx.queue, .execute = &execute };
        runner.start();
        defer runner.stop();
        // Let the runner go idle.
        try io.sleep(.fromMilliseconds(100), .awake);
        const start: std.Io.Timestamp = .now(io, .awake);
        try db.transaction(.{}, Checkout{ .fail = false }, Checkout.place);
        try waitFor({}, hasRun);
        // Woken by the commit, not the 5 s poll.
        try expect(start.durationTo(.now(io, .awake)).toMilliseconds() < 2000);
    }
}

test "queue > refuses a transaction it can't send in" {
    var memory: Queue.Memory = .init(gpa);
    defer memory.deinit();
    const before = use(memory.queue());
    defer zx.queue = before;
    var db = try zx.Db.open(gpa, io, try .parse("sqlite::memory:"), .{});
    defer db.deinit();
    _ = try db.run("CREATE TABLE tx_orders (id INTEGER)", .{});
    try std.testing.expectError(error.TransactionUnsupported, db.transaction(.{}, Checkout{ .fail = false }, Checkout.place));
    try expectEqual(0, memory.count(io));
    try emails.send(io, jobs.flaky, .{1}, .{ .db = db });
    try expectEqual(1, memory.count(io));

    var jobs_db: Queue.Db = try .init(gpa, db, "my_jobs");
    defer jobs_db.deinit();
    try std.testing.expectError(error.TransactionUnsupported, jobs_db.queue().send(io, .{ .body = "x", .tx = db }));
}

fn settle(queue: Queue) !void {
    const store = queue.vtable.store.?;
    const data = queue.userdata;
    const now = Queue.dueAt(io, .zero);
    try queue.send(io, .{ .body = "x" });

    const first = (try claimOne(queue, now + 1000, now + 2000)).?;
    defer first.deinit(gpa);
    try expect(try store.renew(data, io, first, now + 3000));
    try expectEqual(false, try store.renew(data, io, first, now + 4000));
    var held = first;
    held.lease = now + 3000;
    try store.release(data, io, held, .{ .run_at = now, .attempts = 1, .err = error.Nope });

    const second = (try claimOne(queue, now + 1000, now + 5000)).?;
    defer second.deinit(gpa);
    try expectEqual(2, second.attempt);
    try store.bury(data, io, second, error.Nope);
    try expectEqual(null, try claimOne(queue, now + 9000, now + 10_000));

    try queue.send(io, .{ .body = "y" });
    const third = (try claimOne(queue, now + 9000, now + 10_000)).?;
    defer third.deinit(gpa);
    try store.remove(data, io, third);
    try expectEqual(null, try claimOne(queue, now + 20_000, now + 30_000));
}

const Claimer = struct {
    queue: Queue,
    now: i64,
    ids: std.ArrayList([]const u8) = .empty,
    err: ?anyerror = null,

    fn run(c: *Claimer) void {
        c.drain() catch |err| {
            c.err = err;
        };
    }

    fn drain(c: *Claimer) !void {
        while (true) {
            var claimed: [8]Queue.Claimed = undefined;
            const claim = try c.queue.vtable.store.?.claim(c.queue.userdata, gpa, io, c.now, c.now + 600_000, &claimed);
            for (claimed[0..claim.len]) |job| {
                defer job.deinit(gpa);
                try expectEqual(1, job.attempt);
                try c.ids.append(gpa, try gpa.dupe(u8, job.id));
            }
            if (claim.len < claimed.len and (claim.next orelse return) > c.now) return;
        }
    }
};

test "stores > servers that claim at once share the jobs" {
    var databases: Databases = .init();
    defer databases.deinit();
    for (backends) |backend| {
        var db = try databases.open(backend) orelse continue;
        defer db.deinit();
        var jobs_db: Queue.Db = try .init(gpa, db, "tx_jobs");
        defer jobs_db.deinit();
        const queue = jobs_db.queue();
        try settle(queue);
        for (0..200) |_| try queue.send(io, .{ .body = "x" });

        var claimers: [4]Claimer = @splat(.{ .queue = queue, .now = Queue.dueAt(io, .zero) });
        var group: std.Io.Group = .init;
        for (&claimers) |*c| try group.concurrent(io, Claimer.run, .{c});
        try group.await(io);

        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        defer for (&claimers) |*c| {
            for (c.ids.items) |id| gpa.free(id);
            c.ids.deinit(gpa);
        };
        for (&claimers) |*c| {
            if (c.err) |err| return err;
            for (c.ids.items) |id| try expect(!(try seen.getOrPut(gpa, id)).found_existing);
        }
        try expectEqual(200, seen.count());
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
        const claimed = (try claimOne(queue, std.math.maxInt(i64) - 1, std.math.maxInt(i64))).?;
        defer claimed.deinit(gpa);
        try expectEqualStrings("x", claimed.body);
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
