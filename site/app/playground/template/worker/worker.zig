const std = @import("std");

pub fn countPrimes(gpa: std.mem.Allocator, limit: u32) error{OutOfMemory}!u32 {
    const composite = try gpa.alloc(bool, limit);
    defer gpa.free(composite);
    @memset(composite, false);
    var primes: u32 = 0;
    for (2..@max(limit, 2)) |n| {
        if (composite[n]) continue;
        primes += 1;
        var multiple = n * 2;
        while (multiple < limit) : (multiple += n) composite[multiple] = true;
    }
    return primes;
}
