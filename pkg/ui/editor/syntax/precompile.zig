// The build runs this to write every grammar's queries as C (see `precompile.c`).
const std = @import("std");
const queries = @import("queries");
const sources = @import("sources.zig");

const Language = opaque {};

extern fn precompile_open(path: [*:0]const u8) void;
extern fn precompile_text(text: [*]const u8, len: usize) void;
extern fn precompile_query(grammar: [*:0]const u8, kind: [*:0]const u8, language: *const Language, source: [*]const u8, len: u32) void;
extern fn precompile_close() void;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    precompile_open(args[1].ptr);
    const types = comptime structs(@embedFile("query.c"));
    precompile_text(types.ptr, types.len);
    inline for (@typeInfo(queries).@"struct".decl_names) |name| {
        const language = @extern(*const fn () callconv(.c) *const Language, .{ .name = "tree_sitter_" ++ name })();
        const highlights = comptime sources.highlights(name);
        precompile_query(name, "highlights", language, highlights.ptr, highlights.len);
        const injections = comptime sources.injections(name);
        if (injections.len > 0) precompile_query(name, "injections", language, injections.ptr, injections.len);
    }
    precompile_close();
}

// `query.c` up to the end of `struct TSQuery`: includes and types only.
fn structs(comptime source: []const u8) []const u8 {
    @setEvalBranchQuota(10_000_000);
    const start = std.mem.find(u8, source, "\nstruct TSQuery {") orelse @compileError("query.c has no `struct TSQuery`");
    const end = "\n};\n";
    return source[0 .. std.mem.findPos(u8, source, start, end).? + end.len] ++ "\n";
}
