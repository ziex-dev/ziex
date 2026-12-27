// What an editor asks of whoever knows the language: a language server through `Server`,
// or an app's own. Answers are given to the view, whenever they come.
const std = @import("std");
const core = @import("core");
const View = @import("View.zig");
const Buffer = @import("Buffer.zig");

// Says which question an answer is for. The view drops answers it no longer wants.
pub const Ticket = struct { buffer: u32, version: u32, serial: u32 };

pub const Feature = enum { completion, hover, signature, definition, type_definition, implementation, references, symbols, rename, actions, format, format_range };

pub const Provider = struct {
    ctx: *anyopaque,
    supports: *const fn (*anyopaque, *const Buffer, Feature) bool,
    // Characters that ask for `.completion` or `.signature` when typed.
    triggers: ?*const fn (*anyopaque, *const Buffer, Feature) []const []const u8 = null,

    // Answered with `view.completion.give`.
    complete: ?*const fn (*anyopaque, *View, Ticket, pos: u32, trigger: ?[]const u8) void = null,
    // More about the item of that index, with `view.completion.describe`.
    resolve: ?*const fn (*anyopaque, *View, Ticket, data: usize) void = null,
    // `view.tip.giveHover`
    hover: ?*const fn (*anyopaque, *View, Ticket, pos: u32) void = null,
    // `view.tip.giveSignature`
    signature: ?*const fn (*anyopaque, *View, Ticket, pos: u32, trigger: ?[]const u8) void = null,
    // `view.givePlaces`
    find: ?*const fn (*anyopaque, *View, Ticket, Feature, pos: u32) void = null,
    // `view.prompt.giveSymbols`
    symbols: ?*const fn (*anyopaque, *View, Ticket) void = null,
    // `view.edit` for each file, or `view.say`
    rename: ?*const fn (*anyopaque, *View, Ticket, pos: u32, name: []const u8) void = null,
    // `view.prompt.giveActions`
    actions: ?*const fn (*anyopaque, *View, Ticket, from: u32, to: u32) void = null,
    act: ?*const fn (*anyopaque, *View, index: usize) void = null,
    // `view.giveFormat`
    format: ?*const fn (*anyopaque, *View, Ticket, ?Span) void = null,
};

pub const Span = struct { from: u32, to: u32 };

pub const Severity = enum { @"error", warning, info, hint };

pub const Problem = struct {
    from: u32,
    to: u32,
    severity: Severity,
    message: []const u8,
    source: []const u8 = "",
    // Code that does nothing, and code that shouldn't be used.
    unnecessary: bool = false,
    deprecated: bool = false,
};

pub const Kind = enum { text, method, function, constructor, field, variable, class, interface, module, property, unit, value, @"enum", keyword, snippet, color, file, reference, folder, enum_member, constant, @"struct", event, operator, type_parameter };

pub const Item = struct {
    label: []const u8,
    // After the label, like a function's parameters.
    suffix: []const u8 = "",
    detail: []const u8 = "",
    // Markdown.
    documentation: []const u8 = "",
    kind: Kind = .text,
    sort: []const u8 = "",
    // What typing is matched with; the label if empty.
    filter: []const u8 = "",
    insert: []const u8,
    snippet: bool = false,
    // What it replaces; the word at the cursor if null.
    replace: ?Span = null,
    // Made elsewhere along with it, like an import.
    also: []const core.Model.Change = &.{},
    commit: []const []const u8 = &.{},
    preselect: bool = false,
    deprecated: bool = false,
    // For the provider.
    data: usize = 0,
};

pub const Signature = struct {
    label: []const u8,
    // Of the parameter being given, in `label`.
    active: ?Span = null,
    documentation: []const u8 = "",
};

pub const Place = struct {
    uri: []const u8,
    line: u32 = 0,
    // Of the line's characters in `unit`s.
    character: u32 = 0,
    unit: enum { utf8, utf16, utf32 } = .utf8,
    preview: []const u8 = "",
};

pub const Symbol = struct { name: []const u8, detail: []const u8 = "", kind: Kind = .variable, at: Span, depth: u32 = 0 };
