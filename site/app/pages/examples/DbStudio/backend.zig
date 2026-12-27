// What the studio examples share: sample data, and highlighting with tree-sitter.
const std = @import("std");
const zx = @import("zx");
const ui = @import("ui");
const highlighting = @import("editor_core").highlight;

const Engine = ui.studio.Db.Engine;
const worker = zx.worker(@import("worker.zig"));

// For the backends' process-lifetime connection, so it stays off the leak-checked allocator.
pub const persistent = if (zx.platform.isWasmServer()) zx.allocator else std.heap.smp_allocator;

pub const highlighter: ui.studio.Highlighter = .{ .highlight = highlight, .close = close };

fn highlight(_: ?*anyopaque, arena: std.mem.Allocator, request: highlighting.Request) anyerror!highlighting.Response {
    if (comptime !zx.platform.isClient()) return .{};
    return worker.highlight(arena, request);
}

fn close(_: ?*anyopaque, id: u32) void {
    if (comptime !zx.platform.isClient()) return;
    worker.close(id) catch {};
}

pub fn seed(engine: Engine, database: *zx.Db) !void {
    const create = "CREATE TABLE IF NOT EXISTS customers (id ";
    const columns = ", name VARCHAR(255) NOT NULL, email VARCHAR(255) UNIQUE)";
    _ = try database.run(switch (engine) {
        .sqlite, .d1 => create ++ "INTEGER PRIMARY KEY" ++ columns,
        .postgres => create ++ "SERIAL PRIMARY KEY" ++ columns,
        .mysql => create ++ "INTEGER PRIMARY KEY AUTO_INCREMENT" ++ columns,
    }, .empty);

    // Ids are left to the DB so its sequence stays in step; re-seeding dedupes on `email`.
    const rows =
        \\INTO customers (name, email) VALUES
        \\  ('Ada', 'ada@example.com'),
        \\  ('Linus', 'linus@example.com'),
        \\  ('Grace', 'grace@example.com')
    ;
    _ = try database.run(switch (engine) {
        .sqlite, .d1, .postgres => "INSERT " ++ rows ++ " ON CONFLICT DO NOTHING",
        .mysql => "INSERT IGNORE " ++ rows,
    }, .empty);
}
