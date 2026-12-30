// What the studio examples share: sample data, and highlighting in a worker.
const std = @import("std");
const zx = @import("zx");
const kit = @import("kit");

const Engine = kit.studio.Db.Engine;

// For the backends' process-lifetime connection, so it stays off the leak-checked allocator.
pub const persistent = if (zx.platform.isWasmServer()) zx.allocator else std.heap.smp_allocator;

pub const highlighter = kit.code_editor.highlighter.through(zx.client.Worker.of(@import("worker.zig")));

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
