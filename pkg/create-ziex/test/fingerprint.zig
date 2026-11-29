const std = @import("std");

pub const Fingerprint = packed struct(u64) {
    id: u32,
    checksum: u32,

    pub fn generate(io: std.Io, name: []const u8) Fingerprint {
        var source: std.Random.IoSource = .{ .io = io };
        return .{
            .id = source.interface().intRangeLessThan(u32, 1, 0xffffffff),
            .checksum = std.hash.Crc32.hash(name),
        };
    }

    pub fn validate(n: Fingerprint, name: []const u8) bool {
        switch (n.id) {
            0x00000000, 0xffffffff => return false,
            else => return std.hash.Crc32.hash(name) == n.checksum,
        }
    }

    pub fn int(n: Fingerprint) u64 {
        return @bitCast(n);
    }
};

// zig run test/fingerprint.zig -- generate <name> | validate <name> <hex>
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.Usage;
    const cmd = args[1];
    const name = args[2];

    var buf: [20]u8 = undefined;
    const out = if (std.mem.eql(u8, cmd, "generate"))
        try std.fmt.bufPrint(&buf, "0x{x:0>16}\n", .{Fingerprint.generate(io, name).int()})
    else if (std.mem.eql(u8, cmd, "validate")) blk: {
        if (args.len < 4) return error.Usage;
        const hex = args[3];
        const raw = if (std.mem.startsWith(u8, hex, "0x")) hex[2..] else hex;
        const fp: Fingerprint = @bitCast(try std.fmt.parseInt(u64, raw, 16));
        break :blk if (fp.validate(name)) "true\n" else "false\n";
    } else return error.Usage;
    try std.Io.File.stdout().writeStreamingAll(io, out);
}
