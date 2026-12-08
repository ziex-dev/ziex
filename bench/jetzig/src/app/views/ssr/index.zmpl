<main>
@zig {
    const n: u32 = @intCast(zmpl.getT(.integer, "n") orelse 0);
    const arr: [50]u32 = @splat(n);
    for (arr, 0..) |v, i| {
        @partial ssr/item(v: v, i: i)
    }
}
</main>
