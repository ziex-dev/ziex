pub fn Backend(comptime _: type) type {
    @compileError("the playground can't compile SQLite, which is C: use `zx.db` on the server");
}
