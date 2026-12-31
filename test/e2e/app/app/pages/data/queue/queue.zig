const zx = @import("zx");

pub fn welcome(job: zx.Queue.Job, name: []const u8) !void {
    try createTable();
    // A job can run twice, so its id keeps the second run from adding another row.
    _ = try zx.db.run(
        \\INSERT OR IGNORE INTO welcomes (job_id, name, attempt) VALUES (?, ?, ?)
    , .{ job.id, name, job.attempt });
}

pub fn createTable() !void {
    _ = try zx.db.run(
        \\CREATE TABLE IF NOT EXISTS welcomes (job_id TEXT PRIMARY KEY, name TEXT NOT NULL, attempt INTEGER NOT NULL)
    , .{});
}
