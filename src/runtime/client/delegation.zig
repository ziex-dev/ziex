//! Events templates handle as `on<name>`, delegated from the root. JS learns
//! each one's DOM name and flags from its first `listen` record.
const std = @import("std");
const Tag = @import("../core/event.zig").Kind.Tag;

/// A delegated event; its id crosses to JS as a `u8`.
pub const Event = blk: {
    var names: []const []const u8 = &.{};
    for (@typeInfo(Tag).@"enum".field_names) |name| {
        if (@field(Tag, name).delegable()) names = names ++ .{name};
    }
    var values: [names.len]u8 = undefined;
    for (&values, 0..) |*v, i| v.* = i;
    break :blk @Enum(u8, .exhaustive, names[0..names.len], &values);
};

pub fn fromAttributeName(name: []const u8) ?Event {
    if (name.len < 3 or !std.mem.startsWith(u8, name, "on")) return null;
    return std.meta.stringToEnum(Event, name[2..]);
}

pub fn tag(event: Event) Tag {
    return switch (event) {
        inline else => |e| @field(Tag, @tagName(e)),
    };
}

/// `focus`/`blur` don't bubble, so they delegate as `focusin`/`focusout`.
pub fn domName(event: Event) []const u8 {
    return switch (event) {
        .focus => "focusin",
        .blur => "focusout",
        else => @tagName(event),
    };
}

/// Flags for JS, in `pkg/ziex/src/wasm/delegation.ts`.
pub const Flags = bitpack struct(u8) {
    /// Listener attached only while some element handles it.
    high_freq: bool = false,
    /// Non-bubbling: capture listener, dispatched to the target only.
    capture: bool = false,
    passive: bool = false,
    _: u5 = 0,
};

pub fn flags(event: Event) Flags {
    return .{
        .high_freq = switch (event) {
            .mousemove, .pointermove, .pointerrawupdate, .touchmove, .wheel, .scroll, .drag, .dragover, .mouseover, .mouseout, .pointerover, .pointerout, .timeupdate => true,
            else => false,
        },
        .capture = switch (event) {
            .focus, .blur => false,
            else => !tag(event).bubbles(),
        },
        .passive = switch (event) {
            .touchstart, .touchmove, .touchend, .touchcancel, .scroll, .scrollend => true,
            else => false,
        },
    };
}
