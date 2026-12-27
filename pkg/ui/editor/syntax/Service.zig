/// Highlights any number of texts, each known by an id; what a worker wraps.
const Service = @This();

const std = @import("std");
const core = @import("core");
const Document = @import("Document.zig");
const Grammar = @import("Grammar.zig");
const Request = core.highlight.Request;
const Response = core.highlight.Response;

gpa: std.mem.Allocator,
grammars: Document.Grammars,
documents: std.AutoArrayHashMapUnmanaged(u32, *Document) = .empty,

pub fn init(gpa: std.mem.Allocator) Service {
    return .{ .gpa = gpa, .grammars = .init(gpa) };
}

pub fn deinit(self: *Service) void {
    for (self.documents.values()) |d| {
        d.deinit();
        self.gpa.destroy(d);
    }
    self.documents.deinit(self.gpa);
    self.grammars.deinit();
}

pub fn highlight(self: *Service, arena: std.mem.Allocator, r: Request) !Response {
    const name = Grammar.named(r.language) orelse return .{};
    if (r.text) |text| {
        self.close(r.id);
        const d = try self.gpa.create(Document);
        errdefer self.gpa.destroy(d);
        d.* = try .init(self.gpa, &self.grammars, name, text);
        errdefer d.deinit();
        try self.documents.put(self.gpa, r.id, d);
    }
    const d = self.documents.get(r.id) orelse return .{ .unknown = true };
    // Half of the edits would leave another text than the editor's.
    errdefer self.close(r.id);
    for (r.edits) |batch| try d.edit(batch);
    try d.parse();
    return .{ .tokens = try d.tokens(arena, r.from, @min(r.to, d.text.len())), .folds = try d.folds(arena) };
}

pub fn close(self: *Service, id: u32) void {
    const kv = self.documents.fetchSwapRemove(id) orelse return;
    kv.value.deinit();
    self.gpa.destroy(kv.value);
}
