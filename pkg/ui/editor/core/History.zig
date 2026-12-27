/// Undo and redo, in steps of the size a person would expect.
const History = @This();

const std = @import("std");
const change = @import("change.zig");
const Change = change.Change;
const Range = @import("Selection.zig").Range;

// What an edit was; runs of typing or deleting undo together.
pub const Kind = enum { type, delete, other };

// Typing pauses longer than this start a new step.
const group_ms = 500;
const max_events = 1000;

const Side = struct {
    // Each to be made in order.
    steps: std.ArrayList([]const Change) = .empty,
    ranges: []const Range,
    main: u32,

    pub fn deinit(self: *Side, gpa: std.mem.Allocator) void {
        for (self.steps.items) |s| change.free(gpa, s);
        self.steps.deinit(gpa);
        gpa.free(self.ranges);
    }
};

pub const Event = Side;

gpa: std.mem.Allocator,
done: std.ArrayList(Event) = .empty,
undone: std.ArrayList(Event) = .empty,
last_kind: Kind = .other,
last_at: i64 = 0,
// Where the last edit ended, so typing elsewhere starts a new step.
last_end: u32 = 0,
// Set by moving the cursor, and by commands that must undo on their own.
sealed: bool = true,

pub fn deinit(self: *History) void {
    self.clear();
    self.done.deinit(self.gpa);
    self.undone.deinit(self.gpa);
}

pub fn clear(self: *History) void {
    for (self.done.items) |*e| e.deinit(self.gpa);
    self.done.clearRetainingCapacity();
    self.dropRedo();
    self.sealed = true;
}

fn dropRedo(self: *History) void {
    for (self.undone.items) |*e| e.deinit(self.gpa);
    self.undone.clearRetainingCapacity();
}

pub const Edit = struct {
    kind: Kind,
    now: i64,
    // Before the edit.
    ranges: []const Range,
    main: u32,
    // Where it starts and ends in the text before it, and ends in the text after, for grouping.
    start: u32,
    old_end: u32,
    end: u32,
};

// Takes `inverse`, which undoes the edit.
pub fn record(self: *History, inverse: []const Change, edit: Edit) !void {
    self.dropRedo();
    const near = edit.start == self.last_end or edit.old_end == self.last_end;
    const joins = !self.sealed and edit.kind != .other and edit.kind == self.last_kind and
        edit.now - self.last_at < group_ms and near and self.done.items.len > 0;
    if (joins) {
        try self.done.items[self.done.items.len - 1].steps.append(self.gpa, inverse);
    } else {
        if (self.done.items.len >= max_events) {
            var oldest = self.done.orderedRemove(0);
            oldest.deinit(self.gpa);
        }
        var event: Event = .{ .ranges = try self.gpa.dupe(Range, edit.ranges), .main = edit.main };
        errdefer event.deinit(self.gpa);
        try event.steps.append(self.gpa, inverse);
        try self.done.append(self.gpa, event);
    }
    self.last_kind = edit.kind;
    self.last_at = edit.now;
    self.last_end = edit.end;
    self.sealed = false;
}

pub fn seal(self: *History) void {
    self.sealed = true;
}

pub fn canUndo(self: *const History) bool {
    return self.done.items.len > 0;
}

pub fn canRedo(self: *const History) bool {
    return self.undone.items.len > 0;
}
