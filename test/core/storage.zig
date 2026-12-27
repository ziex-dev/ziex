const std = @import("std");
const zx = @import("zx");

const Storage = zx.App.Server.Devtool.Storage;
const protocol = zx.util.devtool.storage;
const Studio = @import("studio_db");

const io = std.testing.io;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn send(arena: std.mem.Allocator, request: protocol.Request) !protocol.Response {
    const body = try std.json.Stringify.valueAlloc(arena, request, .{});
    const json = try Storage.handle(arena, io, body);
    return std.json.parseFromSliceLeaky(protocol.Response, arena, json, .{});
}

fn find(entries: []const protocol.Entry, path: []const u8) ?protocol.Entry {
    for (entries) |e| if (std.mem.eql(u8, e.path, path)) return e;
    return null;
}

test "storage > only the devtool and local pages are trusted" {
    for ([_]?[]const u8{ null, "chrome-extension://abcdef", "https://devtool.ziex.dev", "http://localhost:3000", "http://127.0.0.1:8080", "http://[::1]:3000" }) |origin|
        try expect(zx.util.devtool.origin.trusted(origin));
    for ([_][]const u8{ "null", "https://example.com", "http://localhost.example.com", "https://devtool.ziex.dev.example.com", "file://localhost" }) |origin|
        try expect(!zx.util.devtool.origin.trusted(origin));
}

test "storage > files stay inside their root" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    Storage.env = .{ .data_dir = try arena.print(".zig-cache/tmp/{s}", .{tmp.sub_path}) };
    defer Storage.env = .{};

    try expectEqual(null, (try send(arena, .{ .op = .write, .source = "fs:data", .path = "a/b.txt", .value = "hi" })).err);
    const root = try send(arena, .{ .op = .list, .source = "fs:data" });
    try expect(find(root.entries, "a/").?.dir);
    const sub = try send(arena, .{ .op = .list, .source = "fs:data", .path = "a/" });
    try expectEqual(2, find(sub.entries, "a/b.txt").?.size.?);
    const read = (try send(arena, .{ .op = .read, .source = "fs:data", .path = "a/b.txt" })).value.?;
    try expectEqualStrings("hi", read.data);
    try expect(!read.readonly);

    // Not a whole tree.
    try expect((try send(arena, .{ .op = .delete, .source = "fs:data", .path = "a/" })).err != null);
    try expectEqual(null, (try send(arena, .{ .op = .delete, .source = "fs:data", .path = "a/b.txt" })).err);
    try expectEqualStrings("Not found. It may have been deleted or expired.", (try send(arena, .{ .op = .read, .source = "fs:data", .path = "a/b.txt" })).err.?);

    for ([_][]const u8{ "/etc/passwd", "../x", "a/../../x", "a//b", "./a", "C:/x", "a\\..\\x" }) |path| {
        for ([_]protocol.Op{ .read, .write, .delete, .list }) |op|
            try expectEqualStrings("Invalid path.", (try send(arena, .{ .op = op, .source = "fs:data", .path = path })).err.?);
    }
}

test "storage > project files are read-only and .env is hidden" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const read = (try send(arena, .{ .op = .read, .source = "fs:project", .path = "build.zig.zon" })).value.?;
    try expect(read.readonly);
    for ([_]protocol.Op{ .write, .delete }) |op|
        try expectEqualStrings("This storage is read-only.", (try send(arena, .{ .op = op, .source = "fs:project", .path = "build.zig.zon" })).err.?);
    for ([_][]const u8{ ".env", "config/.env.local", ".ENV" }) |path|
        try expectEqualStrings("Not shown: .env files usually hold secrets.", (try send(arena, .{ .op = .read, .source = "fs:project", .path = path })).err.?);
}

test "storage > kv lists, edits and finds namespaces" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try arena.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    var fs: zx.Kv.Fs = .{ .io = io, .subdir = dir };
    const old = zx.kv;
    zx.kv = fs.kv();
    defer zx.kv = old;
    Storage.env = .{ .kv_dir = dir };
    defer Storage.env = .{};

    try zx.kv.put("one", "1", .{});
    try zx.kv.scoped(.carts).put("two", "2", .{});

    const sources = (try send(arena, .{ .op = .sources })).sources;
    var found: usize = 0;
    for (sources) |s| {
        if (std.mem.eql(u8, s.id, "kv:default") or std.mem.eql(u8, s.id, "kv:carts")) found += 1;
    }
    try expectEqual(2, found);

    try expect(find((try send(arena, .{ .op = .list, .source = "kv:default" })).entries, "one") != null);
    try expectEqualStrings("2", (try send(arena, .{ .op = .read, .source = "kv:carts", .path = "two" })).value.?.data);
    try expectEqual(null, (try send(arena, .{ .op = .write, .source = "kv:carts", .path = "two", .value = "3" })).err);
    try expectEqualStrings("3", (try zx.kv.scoped(.carts).get(arena, "two")).?);
    try expectEqual(null, (try send(arena, .{ .op = .delete, .source = "kv:carts", .path = "two" })).err);
    try expect((try send(arena, .{ .op = .read, .source = "kv:carts", .path = "two" })).err != null);
    try expectEqualStrings("Invalid path.", (try send(arena, .{ .op = .list, .source = "kv:../x" })).err.?);
}

test "storage > db runs, checks and describes its schema" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try zx.Db.open(gpa, io, try .parse("sqlite::memory:"), .{});
    defer db.deinit();
    const old = zx.db;
    zx.db = db;
    defer zx.db = old;
    Storage.env = .{ .engine = .sqlite };
    defer Storage.env = .{};

    const ran = (try send(arena, .{ .op = .query, .source = "db", .limit = 2, .statements = &.{
        .{ .sql = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)" },
        .{ .sql = "INSERT INTO notes (body) VALUES ('a'), ('b'), (?)", .params = &.{.{ .text = "c" }} },
        .{ .sql = "SELECT body FROM notes ORDER BY id" },
        .{ .sql = "SELECT nope FROM notes" },
        .{ .sql = "DROP TABLE notes" },
    } })).statements;
    // Stops at the failure.
    try expectEqual(4, ran.len);
    try expectEqual(3, ran[1].changes);
    try expectEqual(2, ran[2].rows.len);
    try expectEqual(3, ran[2].total);
    try expectEqualStrings("b", ran[2].rows[1][0].text);
    try expect(ran[3].err != null);

    // Checking never runs the statement.
    const checked = (try send(arena, .{ .op = .check, .source = "db", .statements = &.{ .{ .sql = "DELETE FROM notes" }, .{ .sql = "SELEC 1" } } })).statements;
    try expectEqual(null, checked[0].err);
    try expect(checked[1].err != null);
    try expectEqual(3, (try send(arena, .{ .op = .query, .source = "db", .statements = &.{.{ .sql = "SELECT count(*) FROM notes" }} })).statements[0].rows[0][0].integer);

    // Read-only mode is the server's to keep.
    const refused = (try send(arena, .{ .op = .query, .source = "db", .readonly = true, .statements = &.{ .{ .sql = "SELECT 1" }, .{ .sql = "DELETE FROM notes" } } })).statements;
    try expectEqual(1, refused.len);
    try expect(refused[0].err != null);

    // The remote and local paths read the same schema.
    const schema = (try send(arena, .{ .op = .query, .source = "db", .limit = Studio.schema_limit, .statements = &Studio.schemaQueries(.sqlite) })).statements;
    const tables = try Studio.tablesFrom(arena, schema);
    try expectEqual(1, tables.len);
    try expectEqualStrings("notes", tables[0].name);
    try expect(tables[0].columns[0].pk);
    try expect(!tables[0].columns[1].nullable);
    const studio: Studio = .{ .engine = .sqlite };
    try std.testing.expectEqualDeep(tables, try studio.schema(&zx.db, arena, io));
}

test "storage > unknown requests are answered, not thrown" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "", "{", "[]", "{\"op\":\"list\",\"source\":\"nope\"}", "{\"op\":\"query\",\"source\":\"db\"}" }) |body|
        try expect(std.mem.startsWith(u8, try Storage.handle(arena, io, body), "{\"err\":"));
}

test "storage value > text, binary and a cut inside a character" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text: protocol.Value = try .of(arena, "héllo");
    try expectEqual(.text, text.encoding);
    try expectEqualStrings("héllo", text.data);

    const binary: protocol.Value = try .of(arena, "\xff\x00");
    try expectEqual(.base64, binary.encoding);
    try expectEqualStrings("/wA=", binary.data);

    const long = try arena.alloc(u8, protocol.max_value_len + 1);
    @memset(long, 'a');
    @memcpy(long[protocol.max_value_len - 1 ..], "é");
    const cut: protocol.Value = try .of(arena, long);
    try expect(cut.truncated);
    try expectEqual(.text, cut.encoding);
    try expectEqual(protocol.max_value_len - 1, cut.data.len);
}

// --- Studio --- //

test "studio > split" {
    const src = " SELECT 1; -- c\n SELECT ';' AS x ; /* only */ ;\nSELECT $$a;b$$, $1 -- end";
    const spans = try Studio.split(gpa, src);
    defer gpa.free(spans);
    try expectEqual(3, spans.len);
    try expectEqualStrings("SELECT 1", src[spans[0].start..spans[0].end]);
    try expectEqualStrings("SELECT ';' AS x", src[spans[1].start..spans[1].end]);
    try expectEqualStrings("SELECT $$a;b$$, $1", src[spans[2].start..spans[2].end]);
}

test "studio > selectTable quotes only when needed" {
    for ([_]struct { Studio.Engine, []const u8, []const u8 }{
        .{ .sqlite, "customers", "SELECT * FROM customers LIMIT 100;" },
        .{ .postgres, "Order Items", "SELECT * FROM \"Order Items\" LIMIT 100;" },
        .{ .sqlite, "order", "SELECT * FROM \"order\" LIMIT 100;" },
        .{ .mysql, "a`b", "SELECT * FROM `a``b` LIMIT 100;" },
    }) |case| {
        const sql = try Studio.selectTable(gpa, case[0], case[1]);
        defer gpa.free(sql);
        try expectEqualStrings(case[2], sql);
    }
}

test "studio > completion" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const id: Studio.Column = .{ .name = "id", .type = "INTEGER", .nullable = false, .pk = true };
    const email: Studio.Column = .{ .name = "email", .type = "TEXT", .nullable = true, .pk = false };
    const tables = [_]Studio.Table{ .{ .name = "users", .columns = &.{ id, email } }, .{ .name = "orders", .columns = &.{id}, .view = true } };
    for ([_]struct { []const u8, []const u8 }{
        .{ "SELECT i", "users:table orders:view id:users, orders email:users " },
        .{ "SELECT users.", "id:INTEGER email:TEXT " },
        .{ "SELECT \"users\".em", "id:INTEGER email:TEXT " },
        .{ "SELECT nothing.", "" },
    }) |case| {
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        for (try Studio.complete(arena.allocator(), &tables, case[0], case[0].len)) |s| try out.writer.print("{s}:{s} ", .{ s.label, s.detail });
        try expectEqualStrings(case[1], out.written());
    }
}

test "studio > lexer" {
    const src = "SELECT u.id, count(*) FROM users u WHERE name = 'a' AND n > $1 -- x";
    const tokens = try Studio.lexer.tokenize(gpa, src);
    defer gpa.free(tokens);
    const expected = [_]struct { []const u8, Studio.Kind }{
        .{ "SELECT", .keyword },
        .{ "u", .table },
        .{ "id", .column },
        .{ "count", .function },
        .{ "*", .operator },
        .{ "FROM", .keyword },
        .{ "users", .table },
        .{ "u", .column },
        .{ "WHERE", .keyword },
        .{ "name", .column },
        .{ "=", .operator },
        .{ "'a'", .string },
        .{ "AND", .keyword },
        .{ "n", .column },
        .{ ">", .operator },
        .{ "$1", .param },
        .{ "-- x", .comment },
    };
    try expectEqual(expected.len, tokens.len);
    for (expected, tokens) |e, t| {
        try expectEqualStrings(e[0], src[t.start..t.end]);
        try expectEqual(e[1], t.kind);
    }
}

const sample =
    \\CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL, age INTEGER);
    \\CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers, note TEXT);
    \\CREATE TABLE logs (line TEXT);
    \\CREATE VIEW adults AS SELECT * FROM customers WHERE age >= 18;
    \\INSERT INTO customers VALUES (1, 'Ada', 36), (2, 'Linus', NULL), (3, 'O''Brien', 12);
    \\INSERT INTO orders VALUES (10, 1, 'first');
;

const Fixture = struct {
    db: zx.Db,
    tables: []const Studio.Table,
    arena: std.mem.Allocator,

    fn open(arena: std.mem.Allocator) !Fixture {
        var db = try zx.Db.open(gpa, io, try .parse("sqlite::memory:"), .{});
        errdefer db.deinit();
        for (try Studio.split(arena, sample)) |span| _ = try db.run(sample[span.start..span.end], .empty);
        const studio: Studio = .{ .engine = .sqlite };
        return .{ .db = db, .tables = try studio.schema(&db, arena, io), .arena = arena };
    }

    fn query(self: *Fixture, q: protocol.Query) !protocol.Statement {
        const result = protocol.exec(&self.db, self.arena, io, q, 1000);
        if (result.err) |err| {
            std.debug.print("{s}\n{s}\n", .{ q.sql, err.message });
            return error.QueryFailed;
        }
        return result;
    }

    fn origin(self: *Fixture, sql: []const u8) !Studio.origin.Origin {
        const result = try self.query(.{ .sql = sql });
        return Studio.origin.of(self.arena, .sqlite, sql, result.columns, self.tables);
    }
};

test "studio > schema has views and foreign keys" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var f = try Fixture.open(arena_state.allocator());
    defer f.db.deinit();
    try expect(Studio.findTable(f.tables, "adults").?.view);
    const fk = Studio.findTable(f.tables, "orders").?.foreignKey("customer_id").?;
    try expectEqualStrings("customers", fk.table);
    // `REFERENCES customers` leaves the column out.
    try expectEqualStrings("id", fk.target);
}

test "studio > only traceable rows are editable" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var f = try Fixture.open(arena_state.allocator());
    defer f.db.deinit();

    for ([_][]const u8{
        "SELECT * FROM customers LIMIT 100",
        "SELECT c.* FROM customers AS c WHERE age > (SELECT min(age) FROM customers) ORDER BY id",
        "SELECT name, id FROM main.customers c",
        "SELECT id, \"name\" AS age, upper(name) FROM customers -- trailing",
    }) |sql| try expectEqualStrings("", (try f.origin(sql)).why);

    for ([_][]const u8{
        "SELECT name FROM customers",
        "SELECT DISTINCT id, name FROM customers",
        "SELECT customers.id, note FROM customers JOIN orders ON customer_id = customers.id",
        "SELECT customers.id, note FROM customers, orders",
        "SELECT id, name FROM customers GROUP BY name",
        "SELECT id, name FROM customers UNION SELECT id, note FROM orders",
        "SELECT * FROM adults",
        "SELECT * FROM logs",
        "SELECT * FROM (SELECT * FROM customers)",
        "WITH customers AS (SELECT 1 AS id) SELECT * FROM customers",
        "SELECT 1",
    }) |sql| try expect(!(try f.origin(sql)).editable());

    // An alias doesn't pass for the column it's named after, and expressions have none.
    const aliased = try f.origin("SELECT id, name AS age, upper(name) FROM customers");
    try expectEqualStrings("name", aliased.column(1).?.name);
    try expectEqual(null, aliased.column(2));
}

test "studio > edits apply together or not at all" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f = try Fixture.open(arena);
    defer f.db.deinit();
    const st = Studio.statement;
    const table = Studio.findTable(f.tables, "customers").?;
    const id, const name, const age = .{ table.columns[0], table.columns[1], table.columns[2] };

    const good = [_]protocol.Query{
        try st.update(arena, .sqlite, "customers", &.{.{ .column = id, .value = .{ .integer = 2 } }}, &.{
            .{ .column = age, .old = .null, .new = .{ .integer = 54 } },
            .{ .column = name, .old = .{ .text = "Linus" }, .new = .{ .text = "x'); DROP TABLE customers; --" } },
        }),
        try st.insert(arena, .sqlite, "customers", &.{.{ .column = name, .value = .{ .text = "Grace" } }}),
        try st.delete(arena, .sqlite, "customers", &.{.{ .column = id, .value = .{ .integer = 3 } }}),
    };
    const saved = protocol.apply(&f.db, arena, io, .sqlite, &good);
    try expectEqual(null, saved.err);
    try expectEqual(3, saved.changes);
    const rows = (try f.query(.{ .sql = "SELECT name, age FROM customers ORDER BY id" })).rows;
    try expectEqual(3, rows.len);
    try expectEqualStrings("x'); DROP TABLE customers; --", rows[1][0].text);
    try expectEqual(54, rows[1][1].integer);

    // The second one is stale, so the first is undone too, through transactions and D1's batches.
    const stale = [_]protocol.Query{
        try st.insert(arena, .sqlite, "customers", &.{.{ .column = name, .value = .{ .text = "Undone" } }}),
        try st.update(arena, .sqlite, "customers", &.{.{ .column = id, .value = .{ .integer = 1 } }}, &.{
            .{ .column = name, .old = .{ .text = "Not Ada" }, .new = .{ .text = "Lost" } },
        }),
    };
    for ([_]Studio.Engine{ .sqlite, .d1 }) |engine| {
        try expect(std.mem.startsWith(u8, protocol.apply(&f.db, arena, io, engine, &stale).err.?.message, "A row changed"));
        try expectEqual(3, (try f.query(.{ .sql = "SELECT count(*) FROM customers" })).rows[0][0].integer);
    }
    try expectEqual(1, protocol.apply(&f.db, arena, io, .d1, good[1..2]).changes);
}

test "studio > browsing filters, sorts and pages" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f = try Fixture.open(arena);
    defer f.db.deinit();
    const st = Studio.statement;
    const table = Studio.findTable(f.tables, "customers").?;

    const Case = struct { st.View, []const i64 };
    for ([_]Case{
        .{ .{ .table = table }, &.{ 1, 2, 3 } },
        .{ .{ .table = table, .sort = .{ .column = "name", .desc = true } }, &.{ 3, 2, 1 } },
        .{ .{ .table = table, .limit = 1, .offset = 1 }, &.{2} },
        .{ .{ .table = table, .filters = &.{.{ .column = "name", .text = "'b" }} }, &.{3} },
        .{ .{ .table = table, .filters = &.{.{ .column = "name", .text = "%" }} }, &.{} },
        .{ .{ .table = table, .filters = &.{.{ .column = "age", .text = "null" }} }, &.{2} },
        .{ .{ .table = table, .filters = &.{ .{ .column = "age", .text = ">= 12" }, .{ .column = "id", .text = "<3" } } }, &.{1} },
        .{ .{ .sql = "SELECT * FROM customers WHERE id > 1 -- why", .sort = .{ .column = "id", .desc = true } }, &.{ 3, 2 } },
        .{ .{ .sql = "WITH a AS (SELECT 7 AS id) SELECT * FROM a" }, &.{7} },
    }) |case| {
        const rows = (try f.query(try st.browse(arena, .sqlite, case[0]))).rows;
        try expectEqual(case[1].len, rows.len);
        for (case[1], rows) |id, row| try expectEqual(id, row[0].integer);
        if (case[0].limit == 100) try expectEqual(@as(i64, @intCast(rows.len)), (try f.query(try st.count(arena, .sqlite, case[0]))).rows[0][0].integer);
    }
    try expectEqualStrings(
        "SELECT * FROM customers WHERE age > $1 AND name::text ILIKE $2 ESCAPE '!' ORDER BY id LIMIT 100",
        (try st.browse(arena, .postgres, .{ .table = table, .filters = &.{ .{ .column = "age", .text = ">5" }, .{ .column = "name", .text = "a" } } })).sql,
    );
    try expect(st.browsable("SELECT 1"));
    try expect(!st.browsable("PRAGMA table_info(x)"));
    try expect(!st.browsable("WITH a AS (SELECT 1) DELETE FROM b"));
}

test "studio > statements: what reads, what's risky, what takes values" {
    const sql = zx.util.devtool.sql;
    for ([_][]const u8{ "SELECT 1", " -- hi\n(SELECT 'delete')", "EXPLAIN SELECT 1", "PRAGMA table_info(x)", "PRAGMA user_version;", "WITH a AS (SELECT 1) SELECT * FROM a;", "SHOW TABLES" }) |s| try expect(sql.isRead(s));
    for ([_][]const u8{ "DELETE FROM a", "WITH a AS (DELETE FROM b RETURNING *) SELECT * FROM a", "SELECT * INTO b FROM a", "EXPLAIN ANALYZE DELETE FROM a", "PRAGMA user_version = 3", "PRAGMA journal_mode(wal)", "SELECT 1; DROP TABLE a", "VACUUM" }) |s| try expect(!sql.isRead(s));

    const Case = struct { []const u8, ?sql.Risk };
    for ([_]Case{
        .{ "DELETE FROM a", .delete_all },
        .{ "update a set b = (select 1 where 1)", .update_all },
        .{ "WITH x AS (SELECT 1) DELETE FROM a", .delete_all },
        .{ "DROP TABLE a", .drop },
        .{ "TRUNCATE a", .truncate },
        .{ "DELETE FROM a WHERE id = 1", null },
        .{ "INSERT INTO a VALUES (1) ON CONFLICT DO UPDATE SET b = 1", null },
        .{ "SELECT * FROM a FOR UPDATE", null },
        .{ "CREATE TABLE a (b INT REFERENCES c ON DELETE CASCADE)", null },
        .{ "EXPLAIN DELETE FROM a", null },
    }) |case| try expectEqual(case[1], sql.riskOf(case[0]));

    try expectEqual(2, sql.paramCount("SELECT ?, '?', ? -- ?"));
    try expectEqual(2, sql.paramCount("SELECT $2, $1, $1, $$ $9 $$"));
}

test "studio > literals, exports and structs" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const f = Studio.format;
    const Cell = protocol.Cell;

    try expectEqualStrings("SELECT 'it''s', NULL, '?'", try Studio.statement.inlined(arena, .sqlite, .{ .sql = "SELECT ?, ?, '?'", .params = &.{ .{ .text = "it's" }, .null } }));
    try expectEqualStrings("SELECT 'a\\\\b'", try Studio.statement.inlined(arena, .mysql, .{ .sql = "SELECT ?", .params = &.{.{ .text = "a\\b" }} }));

    const columns = [_][]const u8{ "id", "full name" };
    const rows = [_][]const Cell{ &.{ .{ .integer = 1 }, .{ .text = "a \"b\", c" } }, &.{ .null, .{ .text = "" } } };
    try expectEqualStrings("id,full name\r\n1,\"a \"\"b\"\", c\"\r\n,\"\"\r\n", try f.write(arena, .csv, .sqlite, "t", &columns, &rows));
    try expectEqualStrings("INSERT INTO t (id, \"full name\") VALUES (1, 'a \"b\", c');\nINSERT INTO t (id, \"full name\") VALUES (NULL, '');\n", try f.write(arena, .sql, .sqlite, "t", &columns, &rows));
    const json = try std.json.parseFromSliceLeaky([]const struct { id: ?i64, @"full name": []const u8 }, arena, try f.write(arena, .json, .sqlite, "t", &columns, &rows), .{});
    try expectEqual(null, json[1].id);

    try expectEqualStrings("const OrderItems = struct {\n    id: i64,\n    @\"type\": ?[]const u8,\n    paid: bool,\n};\n", try f.zigStruct(arena, "order_items", &.{
        .{ .name = "id", .type = "INTEGER", .nullable = true, .pk = true },
        .{ .name = "type", .type = "varchar(9)", .nullable = true, .pk = false },
        .{ .name = "paid", .type = "boolean", .nullable = false, .pk = false },
    }));
}

test "studio > CSV import round-trips and explains itself" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f = try Fixture.open(arena);
    defer f.db.deinit();
    const table = Studio.findTable(f.tables, "customers").?;

    var csv: std.Io.Writer.Allocating = .init(arena);
    try csv.writer.writeAll("name;age\r\n\"a;\"\"b\"\"\nc\";7\n\"\";\n");
    for (0..200) |i| try csv.writer.print("n{d};{d}\n", .{ i, i });
    const import = try Studio.format.importCsv(arena, table, csv.written());
    try expectEqualStrings("", import.problem);
    const queries = try Studio.statement.insertMany(arena, .sqlite, "customers", import.columns, import.rows);
    for (queries) |q| try expect(q.params.len <= 90);
    try expectEqual(202, protocol.apply(&f.db, arena, io, .sqlite, queries).changes);
    const rows = (try f.query(.{ .sql = "SELECT name, age FROM customers WHERE id IN (4, 5) ORDER BY id" })).rows;
    try expectEqualStrings("a;\"b\"\nc", rows[0][0].text);
    try expectEqual(7, rows[0][1].integer);
    try expectEqualStrings("", rows[1][0].text);
    try expect(rows[1][1] == .null);

    for ([_][]const u8{ "", "name\n", "nope\n1\n", "name,name\na,b\n", "name,age\na\n", "name\n\"a\n", "name\n\"a\"b\n" }) |bad|
        try expect((try Studio.format.importCsv(arena, table, bad)).problem.len > 0);
}

test "studio > plans read the same for every engine" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f = try Fixture.open(arena);
    defer f.db.deinit();
    const plan = Studio.plan;

    const scan = try plan.parse(arena, .sqlite, try f.query(.{ .sql = try plan.explain(arena, .sqlite, "SELECT * FROM customers ORDER BY name") }));
    try expect(scan[0].scan);
    const search = try plan.parse(arena, .sqlite, try f.query(.{ .sql = try plan.explain(arena, .sqlite, "SELECT * FROM customers WHERE id = 1") }));
    for (search) |n| try expect(!n.scan);

    const postgres = try plan.parse(arena, .postgres, .{ .rows = &.{
        &.{.{ .text = "Hash Join  (cost=1..2)" }},                   &.{.{ .text = "  Hash Cond: (a.id = b.id)" }},
        &.{.{ .text = "  ->  Seq Scan on a  (cost=0..1)" }},         &.{.{ .text = "  ->  Hash  (cost=1..1)" }},
        &.{.{ .text = "        ->  Index Scan using b_pkey on b" }},
    } });
    for ([_]usize{ 0, 1, 1, 1, 2 }, postgres) |depth, n| try expectEqual(depth, n.depth);
    try expect(postgres[2].scan);
    const mysql = try plan.parse(arena, .mysql, .{ .rows = &.{&.{.{ .text = "-> Sort: a.x\n    -> Table scan on a  (rows=3)\n" }}} });
    try expectEqual(1, mysql[1].depth);
    try expect(mysql[1].scan);
}

test "studio > the diagram places every table and link" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f = try Fixture.open(arena);
    defer f.db.deinit();
    const d = try Studio.diagram.layout(arena, f.tables);
    try expectEqual(f.tables.len, d.boxes.len);
    try expectEqual(1, d.links.len);
    for (d.boxes, 0..) |a, i| for (d.boxes[i + 1 ..]) |b| {
        try expect(a.x != b.x or a.y + a.height <= b.y or b.y + b.height <= a.y);
    };

    // Two tables that refer to each other.
    const columns = [_]Studio.Column{.{ .name = "id", .type = "", .nullable = false, .pk = true }};
    const cycle = try Studio.diagram.layout(arena, &.{
        .{ .name = "a", .columns = &columns, .foreign_keys = &.{.{ .column = "id", .table = "b", .target = "id" }} },
        .{ .name = "b", .columns = &columns, .foreign_keys = &.{.{ .column = "id", .table = "a", .target = "id" }} },
    });
    try expectEqual(2, cycle.links.len);
}
