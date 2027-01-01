const std = @import("std");
const astgen = @import("astgen.zig");
const names = @import("names.zig");

// WebIDL primitive -> Zig type mapping.
// Returns null to signal "skip this field" for unsupported types.
fn idlToZig(idl_type: []const u8, nullable: bool) ?[]const u8 {
    const inner: []const u8 = blk: {
        if (eql(idl_type, "boolean")) break :blk "bool";
        if (eql(idl_type, "long") or eql(idl_type, "signed long")) break :blk "i32";
        if (eql(idl_type, "unsigned long")) break :blk "u32";
        if (eql(idl_type, "short")) break :blk "i16";
        if (eql(idl_type, "unsigned short")) break :blk "u16";
        if (eql(idl_type, "long long")) break :blk "i64";
        if (eql(idl_type, "unsigned long long")) break :blk "u64";
        if (eql(idl_type, "octet") or eql(idl_type, "byte")) break :blk "u8";
        if (eql(idl_type, "double") or
            eql(idl_type, "float") or
            eql(idl_type, "DOMHighResTimeStamp") or
            eql(idl_type, "CSSNumberish")) break :blk "f64";
        if (eql(idl_type, "DOMString") or
            eql(idl_type, "USVString") or
            eql(idl_type, "CSSOMString")) break :blk "[]const u8";
        // EventTarget gets a common-fields sub-struct (see `Target` below)
        if (eql(idl_type, "EventTarget") or
            eql(idl_type, "Element") or
            eql(idl_type, "HTMLElement") or
            eql(idl_type, "Node")) break :blk "Target";
        // Anything else (exotic interface, union, array, promise, …) is skipped
        return null;
    };

    if (nullable) {
        const buf = std.heap.page_allocator.alloc(u8, inner.len + 1) catch return null;
        buf[0] = '?';
        @memcpy(buf[1..], inner);
        return buf;
    }
    return inner;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isZigKeyword(name: []const u8) bool {
    const keywords = [_][]const u8{
        "addrspace", "align",  "allowzero",   "and",            "anyframe", "anytype",
        "asm",       "async",  "await",       "break",          "callconv", "catch",
        "comptime",  "const",  "continue",    "defer",          "else",     "enum",
        "errdefer",  "error",  "export",      "extern",         "fn",       "for",
        "if",        "inline", "linksection", "noalias",        "noinline", "nosuspend",
        "opaque",    "or",     "orelse",      "packed",         "pub",      "resume",
        "return",    "struct", "suspend",     "switch",         "test",     "threadlocal",
        "try",       "union",  "unreachable", "usingnamespace", "var",      "volatile",
        "while",
    };
    for (keywords) |keyword| {
        if (eql(name, keyword)) return true;
    }
    return false;
}

fn zigIdent(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    if (isValidIdent(name) and !isZigKeyword(name)) return name;
    return try allocator.print("@\"{s}\"", .{name});
}

// `client_x` -> `clientX`, as the generated `propertyName` does without its acronym map.
fn snakeToCamel(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var upper = false;
    for (name) |c| {
        if (c == '_') {
            upper = true;
            continue;
        }
        try out.append(allocator, if (upper) std.ascii.toUpper(c) else c);
        upper = false;
    }
    return out.toOwnedSlice(allocator);
}

// Converts a camelCase WebIDL identifier to snake_case for Zig field naming.
// Runs of uppercase letters are treated as acronyms, so `blockedURI` → `blocked_uri`
// and `newURL` → `new_url`. The original camelCase is preserved separately as the
// JS property name to read from the underlying DOM event object.
fn camelToSnake(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name, 0..) |c, i| {
        const is_upper = c >= 'A' and c <= 'Z';
        if (is_upper and i > 0) {
            const prev = name[i - 1];
            const prev_is_lower = prev >= 'a' and prev <= 'z';
            const next_is_lower = (i + 1 < name.len) and name[i + 1] >= 'a' and name[i + 1] <= 'z';
            const prev_is_upper = prev >= 'A' and prev <= 'Z';
            if (prev_is_lower or (prev_is_upper and next_is_lower)) {
                try out.append(allocator, '_');
            }
        }
        if (is_upper) {
            try out.append(allocator, c - 'A' + 'a');
        } else {
            try out.append(allocator, c);
        }
    }
    return out.toOwnedSlice(allocator);
}

// A parsed interface: flat list of (name, zig_type) after resolving inheritance.
const Interface = struct {
    name: []const u8,
    fields: std.ArrayList(Field),
    href: []const u8 = "",

    const Field = struct {
        name: []const u8,
        js_name: []const u8,
        zig_type: []const u8,
    };
};

const out_path = "src/runtime/core/event.zig";

// `KeyboardEvent` -> `Keyboard`, `XRSessionEvent` -> `XrSession`; the bare `Event` is `Base`.
fn structName(a: std.mem.Allocator, iface: []const u8) ![]const u8 {
    if (eql(iface, "Event")) return "Base";
    return names.title(a, iface[0 .. iface.len - "Event".len]);
}

// An event name as a Zig identifier, `@"..."`-quoted when it has to be.
fn ident(name: []const u8) std.fmt.Alt([]const u8, formatIdent) {
    return .{ .data = name };
}

fn formatIdent(name: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (isValidIdent(name) and !isZigKeyword(name)) return w.writeAll(name);
    try w.print("@\"{s}\"", .{name});
}

fn lessThan(_: void, l: []const u8, r: []const u8) bool {
    return std.mem.lessThan(u8, l, r);
}

// events <webref_dir>
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.Usage;
    var webref = try std.Io.Dir.cwd().openDir(init.io, args[1], .{});
    defer webref.close(init.io);

    const source = try generate(io, allocator, webref);
    defer allocator.free(source);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = source });
    std.debug.print("Generated {s}\n", .{out_path});
}

pub fn generate(io: std.Io, allocator: std.mem.Allocator, webref: std.Io.Dir) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // -------------------------------------------------------------------------
    // Step 1: build a global name->members map by scanning all idlparsed specs.
    // Key: interface name, Value: array of raw member JSON objects.
    // -------------------------------------------------------------------------
    var raw_members: std.StringHashMapUnmanaged(std.ArrayList(std.json.Value)) = .empty;
    var raw_inheritance: std.StringHashMapUnmanaged([]const u8) = .empty;

    // Events elements take as an `on<name>` attribute.
    var handlers: std.StringHashMapUnmanaged(void) = .empty;

    var spec_dir = try webref.openDir(io, "ed/idlparsed", .{ .iterate = true });
    defer spec_dir.close(io);
    var it = spec_dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        const content = try spec_dir.readFileAlloc(io, entry.name, a, .unlimited);
        const parsed = std.json.parseFromSlice(std.json.Value, a, content, .{}) catch continue;
        const idlp = parsed.value.object.get("idlparsed") orelse continue;
        const idl_names = (idlp.object.get("idlNames") orelse continue).object;

        for (idl_names.keys(), idl_names.values()) |name, def| {
            if (isHandlerMixin(name)) try collectHandlers(a, def, &handlers);
            const def_type = (def.object.get("type") orelse continue).string;
            if (!eql(def_type, "interface")) continue;
            if (!std.mem.endsWith(u8, name, "Event")) continue;
            if (std.mem.find(u8, name, "Init") != null) continue;

            // Record inheritance
            if (def.object.get("inheritance")) |inh| {
                if (inh != .null and inh != .string) {} else if (inh == .string) {
                    try raw_inheritance.put(a, name, inh.string);
                }
            }

            const members_json = (def.object.get("members") orelse continue).array;
            const entry2 = try raw_members.getOrPut(a, name);
            if (!entry2.found_existing) {
                entry2.value_ptr.* = .empty;
            }
            for (members_json.items) |m| {
                const mtype = (m.object.get("type") orelse continue).string;
                if (!eql(mtype, "attribute")) continue;
                try entry2.value_ptr.append(a, m);
            }
        }

        // Also handle idlExtendedNames (partials)
        const idl_ext = (idlp.object.get("idlExtendedNames") orelse continue).object;
        for (idl_ext.keys(), idl_ext.values()) |name, partials| {
            if (isHandlerMixin(name)) for (partials.array.items) |partial| try collectHandlers(a, partial, &handlers);
            if (!std.mem.endsWith(u8, name, "Event")) continue;
            if (std.mem.find(u8, name, "Init") != null) continue;
            for (partials.array.items) |partial| {
                const members_json = (partial.object.get("members") orelse continue).array;
                const entry2 = try raw_members.getOrPut(a, name);
                if (!entry2.found_existing) {
                    entry2.value_ptr.* = .empty;
                }
                for (members_json.items) |m| {
                    const mtype = (m.object.get("type") orelse continue).string;
                    if (!eql(mtype, "attribute")) continue;
                    try entry2.value_ptr.append(a, m);
                }
            }
        }
    }

    // -------------------------------------------------------------------------
    // Step 2: flatten inheritance chains into resolved Interface structs.
    // -------------------------------------------------------------------------
    var interfaces: std.StringHashMapUnmanaged(Interface) = .empty;

    var key_it = raw_members.keyIterator();
    while (key_it.next()) |key| {
        const name = key.*;
        if (interfaces.contains(name)) continue;
        try resolveInterface(name, a, &raw_members, &raw_inheritance, &interfaces);
    }

    // -------------------------------------------------------------------------
    // Step 3: load events.json → event-name to interface map
    // -------------------------------------------------------------------------
    const events_content = try webref.readFileAlloc(io, "ed/events.json", a, .unlimited);
    const events_parsed = try std.json.parseFromSlice(std.json.Value, a, events_content, .{});
    const events_array = events_parsed.value.array;

    // Deduplicate: one canonical event name -> interface name
    var event_map: std.StringHashMapUnmanaged([]const u8) = .empty;
    // Bubbling when fired at an element; an event can do both on different elements.
    var bubbling: std.StringHashMapUnmanaged(void) = .empty;
    var non_bubbling: std.StringHashMapUnmanaged(void) = .empty;
    for (events_array.items) |ev| {
        const ev_type = (ev.object.get("type") orelse continue).string;
        if (ev.object.get("targets")) |targets| for (targets.array.items) |t| {
            const target = (t.object.get("target") orelse continue).string;
            if (!std.mem.endsWith(u8, target, "Element") and !eql(target, "Node") and !eql(target, "Document")) continue;
            const b = t.object.get("bubbles") orelse continue;
            if (b != .bool) continue;
            try (if (b.bool) &bubbling else &non_bubbling).put(a, ev_type, {});
        };
        const iface = (ev.object.get("interface") orelse continue).string;
        if (!event_map.contains(ev_type)) {
            try event_map.put(a, ev_type, iface);
        }
    }

    const interface_overrides = [_]struct { ev: []const u8, iface: []const u8 }{
        .{ .ev = "click", .iface = "PointerEvent" },
        .{ .ev = "auxclick", .iface = "PointerEvent" },
        .{ .ev = "contextmenu", .iface = "PointerEvent" },
        .{ .ev = "dblclick", .iface = "MouseEvent" },
        .{ .ev = "focus", .iface = "FocusEvent" },
        .{ .ev = "blur", .iface = "FocusEvent" },
        // Window/worker/WebSocket messages, not the service worker variant.
        .{ .ev = "message", .iface = "MessageEvent" },
        .{ .ev = "messageerror", .iface = "MessageEvent" },
    };
    for (interface_overrides) |o| {
        if (interfaces.get(o.iface)) |iface| {
            if (iface.fields.items.len > 0) {
                try event_map.put(a, o.ev, o.iface);
            }
        }
    }

    // -------------------------------------------------------------------------
    // Step 4: emit Zig source via astgen
    // -------------------------------------------------------------------------
    var file = astgen.File.init(allocator);
    defer file.deinit();

    try file.addRaw(
        \\//! Generated by tools/codegen/events.zig - do not edit manually.
        \\//! Run `zig build gen -- events` to regenerate.
        \\//!
        \\//! Typed snapshots of browser DOM events, shared by `zx.client.Event.Of(T)`
        \\//! and `zx.server.Event.Of(T)`. The event's type travels as `Kind`, not a field.
        \\const std = @import("std");
    );

    // Emit EventTarget helper struct first. Field names are snake_case; the
    // original camelCase DOM property names are resolved via `propertyName` below.
    try file.addRaw(
        \\/// Minimal representation of EventTarget/Element for use as a nested field.
        \\/// Contains the most commonly accessed DOM element properties.
        \\pub const Target = struct {
        \\    tag_name: []const u8 = "",
        \\    id: []const u8 = "",
        \\    name: []const u8 = "",
        \\    value: []const u8 = "",
        \\    @"type": []const u8 = "",
        \\    checked: bool = false,
        \\    disabled: bool = false,
        \\};
    );

    // Track snake_case → camelCase for every field whose names differ, so that
    // `Event.as(T, …)` can translate Zig field names back to the JS property
    // name when reading from the native DOM event object.
    // Only names plain camelCase gets wrong: acronyms, e.g. `new_url` -> `newURL`.
    var acronyms: std.StringHashMapUnmanaged([]const u8) = .empty;

    // Emit each interface struct, sorted for stable output.
    var iface_names: std.ArrayList([]const u8) = .empty;
    var iface_it = interfaces.keyIterator();
    while (iface_it.next()) |k| try iface_names.append(a, k.*);
    std.mem.sort([]const u8, iface_names.items, {}, lessThan);
    for (iface_names.items) |iface_name| {
        const iface = interfaces.get(iface_name).?;
        if (iface.fields.items.len == 0) continue;
        const container = try file.addStruct(try structName(a, iface.name));
        for (iface.fields.items) |field| {
            // The type is the event's `Kind`, sent beside the data.
            if (eql(field.name, "type")) continue;
            // For string types we need a default of "" so zero-init works
            const default: ?[]const u8 = blk: {
                if (eql(field.zig_type, "[]const u8")) break :blk "\"\"";
                if (eql(field.zig_type, "bool")) break :blk "false";
                if (std.mem.startsWith(u8, field.zig_type, "?")) break :blk "null";
                if (eql(field.zig_type, "Target")) break :blk ".{}";
                break :blk "0";
            };
            try container.addField(file.arena.allocator(), "", try zigIdent(file.arena.allocator(), field.name), field.zig_type, default);
            if (!eql(field.name, field.js_name)) {
                if (!eql(try snakeToCamel(a, field.name), field.js_name)) {
                    _ = try acronyms.getOrPutValue(a, field.name, field.js_name);
                }
            }
        }
    }

    // Collect (event_name, iface_name) pairs that have a backing struct so we can
    // emit the `Kind` enum and the `Interface` switch in one pass, sorted by event name.
    const Pair = struct { ev: []const u8, iface: []const u8 };
    var pairs: std.ArrayList(Pair) = .empty;
    var ev_it = event_map.iterator();
    while (ev_it.next()) |entry| {
        const ev_name = entry.key_ptr.*;
        const iface_name = entry.value_ptr.*;
        if (!interfaces.contains(iface_name)) continue;
        if (interfaces.get(iface_name).?.fields.items.len == 0) continue;
        try pairs.append(a, .{ .ev = ev_name, .iface = try structName(a, iface_name) });
    }
    std.mem.sort(Pair, pairs.items, {}, struct {
        fn lt(_: void, l: Pair, r: Pair) bool {
            return std.mem.lessThan(u8, l.ev, r.ev);
        }
    }.lt);

    var aliases: std.Io.Writer.Allocating = .init(a);
    const w = &aliases.writer;

    // Tags are declared literally so ZLS completes them. Sorted with a fixed
    // backing type, so an event added upstream only shifts the tags after it.
    try w.writeAll(
        \\/// A DOM event name, or `custom` with the name of any other event.
        \\/// Compare with a tag (`kind == .keydown`) or switch on it.
        \\pub const Kind = union(Tag) {
        \\
    );
    for (pairs.items) |p| try w.print("    {f},\n", .{ident(p.ev)});
    try w.writeAll(
        \\    custom: []const u8,
        \\
        \\    /// Sent to the server as its integer value.
        \\    pub const Tag = enum(u16) {
        \\
    );
    for (pairs.items) |p| try w.print("        {f},\n", .{ident(p.ev)});
    try w.writeAll(
        \\        custom,
        \\
        \\        /// Elements take it as an `on<name>` attribute, so templates can delegate it.
        \\        pub fn delegable(tag: Tag) bool {
        \\            return switch (tag) {
        \\
    );
    try writeCases(w, pairs.items, &handlers, "true", "false");
    try w.writeAll(
        \\
        \\        /// Bubbles when fired at an element.
        \\        pub fn bubbles(tag: Tag) bool {
        \\            return switch (tag) {
        \\
    );
    var nb: std.StringHashMapUnmanaged(void) = .empty;
    for (pairs.items) |p| {
        // Only the document's scrolls bubble.
        const element_only = eql(p.ev, "scroll") or eql(p.ev, "scrollend");
        if (element_only or (non_bubbling.contains(p.ev) and !bubbling.contains(p.ev))) try nb.put(a, p.ev, {});
    }
    try writeCases(w, pairs.items, &nb, "false", "true");
    try w.writeAll(
        \\    };
        \\
        \\    /// The `Kind` named `event_name`: a DOM event, else `custom` borrowing `event_name`.
        \\    pub fn parse(event_name: []const u8) Kind {
        \\        return by_name.get(event_name) orelse .{ .custom = event_name };
        \\    }
        \\
        \\    /// The event name, as the DOM's `event.type` has it.
        \\    pub fn name(kind: Kind) []const u8 {
        \\        return switch (kind) {
        \\            .custom => |n| n,
        \\            else => @tagName(kind),
        \\        };
        \\    }
        \\
        \\    // `.keydown`, or `.{ .custom = "my-event" }`.
        \\    pub fn format(kind: Kind, w: *std.Io.Writer) std.Io.Writer.Error!void {
        \\        switch (kind) {
        \\            .custom => |n| try w.print(".{{ .custom = \"{s}\" }}", .{n}),
        \\            else => try w.print(".{s}", .{@tagName(kind)}),
        \\        }
        \\    }
        \\};
        \\
        \\// Built from the tags: a runtime switch over them would be a 300-arm jump table.
        \\const by_name: std.StaticStringMap(Kind) = .initComptime(kvs: {
        \\    const names = @typeInfo(Kind.Tag).@"enum".field_names;
        \\    var kvs: [names.len - 1]struct { []const u8, Kind } = undefined;
        \\    for (names[0 .. names.len - 1], &kvs) |n, *kv| kv.* = .{ n, @unionInit(Kind, n, {}) };
        \\    break :kvs kvs;
        \\});
        \\
        \\
    );

    // `Interface(.click)` keeps the event -> struct mapping in one generated place.
    try w.writeAll("/// The DOM interface an event has, e.g. `Interface(.keydown) == Keyboard`; `Base` for custom events.\n");
    try w.writeAll("pub fn Interface(comptime tag: Kind.Tag) type {\n");
    try w.writeAll("    return switch (tag) {\n");
    for (pairs.items) |p| try w.print("        .{f} => {s},\n", .{ ident(p.ev), p.iface });
    try w.writeAll("        .custom => Base,\n");
    try w.writeAll("    };\n");
    try w.writeAll("}\n\n");

    // `Event.as` reads each field from the DOM event by its property name.
    try w.writeAll(
        \\/// The DOM property a field reads, e.g. `client_x` -> `clientX`.
        \\pub fn propertyName(comptime field: []const u8) []const u8 {
        \\    return comptime acronyms.get(field) orelse camelCase(field);
        \\}
        \\
        \\fn camelCase(comptime field: []const u8) []const u8 {
        \\    comptime {
        \\        var out: []const u8 = "";
        \\        var upper = false;
        \\        for (field) |c| {
        \\            if (c == '_') {
        \\                upper = true;
        \\                continue;
        \\            }
        \\            out = out ++ &[_]u8{if (upper) std.ascii.toUpper(c) else c};
        \\            upper = false;
        \\        }
        \\        return out;
        \\    }
        \\}
        \\
        \\// Fields whose property spells an acronym in capitals.
        \\const acronyms = std.StaticStringMap([]const u8).initComptime(.{
        \\
    );
    var sorted_keys: std.ArrayList([]const u8) = .empty;
    var acronym_it = acronyms.keyIterator();
    while (acronym_it.next()) |k| try sorted_keys.append(a, k.*);
    std.mem.sort([]const u8, sorted_keys.items, {}, lessThan);
    for (sorted_keys.items) |k| try w.print("    .{{ \"{s}\", \"{s}\" }},\n", .{ k, acronyms.get(k).? });
    try w.writeAll("});");

    try file.addRaw(aliases.written());

    return try file.finish();
}

// `.a, .b => yes, else => no`, over the tags in `pick`.
fn writeCases(w: *std.Io.Writer, pairs: anytype, pick: *const std.StringHashMapUnmanaged(void), yes: []const u8, no: []const u8) !void {
    try w.writeAll("                ");
    var first = true;
    for (pairs) |p| {
        if (!pick.contains(p.ev)) continue;
        if (!first) try w.writeAll(", ");
        try w.print(".{f}", .{ident(p.ev)});
        first = false;
    }
    try w.print(" => {s},\n                else => {s},\n            }};\n        }}\n", .{ yes, no });
}

fn isHandlerMixin(name: []const u8) bool {
    return eql(name, "GlobalEventHandlers") or eql(name, "DocumentAndElementEventHandlers");
}

// `on<name>` EventHandler attributes exposed on Window.
fn collectHandlers(a: std.mem.Allocator, def: std.json.Value, out: *std.StringHashMapUnmanaged(void)) !void {
    const members = (def.object.get("members") orelse return).array;
    for (members.items) |m| {
        const name = (m.object.get("name") orelse continue);
        if (name != .string or !std.mem.startsWith(u8, name.string, "on")) continue;
        const t = m.object.get("idlType") orelse continue;
        const inner = t.object.get("idlType") orelse continue;
        if (inner != .string or !std.mem.endsWith(u8, inner.string, "EventHandler")) continue;
        if (!exposedOnWindow(m)) continue;
        try out.put(a, try a.dupe(u8, name.string[2..]), {});
    }
}

fn exposedOnWindow(m: std.json.Value) bool {
    const attrs = m.object.get("extAttrs") orelse return true;
    for (attrs.array.items) |x| {
        const n = x.object.get("name") orelse continue;
        if (n != .string or !eql(n.string, "Exposed")) continue;
        const rhs = x.object.get("rhs") orelse return true;
        if (rhs != .object) return true;
        const t = rhs.object.get("type") orelse return true;
        if (t == .string and eql(t.string, "*")) return true;
        const v = rhs.object.get("value") orelse return true;
        if (v == .string) return eql(v.string, "Window");
        if (v == .array) {
            for (v.array.items) |item| {
                const iv = item.object.get("value") orelse continue;
                if (iv == .string and eql(iv.string, "Window")) return true;
            }
            return false;
        }
        return true;
    }
    return true;
}

fn isValidIdent(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |c, i| {
        const ok = (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            c == '_' or
            (i > 0 and c >= '0' and c <= '9');
        if (!ok) return false;
    }
    return true;
}

fn resolveInterface(
    name: []const u8,
    a: std.mem.Allocator,
    raw_members: *std.StringHashMapUnmanaged(std.ArrayList(std.json.Value)),
    raw_inheritance: *std.StringHashMapUnmanaged([]const u8),
    out: *std.StringHashMapUnmanaged(Interface),
) !void {
    if (out.contains(name)) return;

    var fields: std.ArrayList(Interface.Field) = .empty;
    var seen_names: std.StringHashMapUnmanaged(void) = .empty;

    // Walk inheritance chain depth-first: child fields first, then parent
    var current: ?[]const u8 = name;
    while (current) |iname| {
        if (raw_members.get(iname)) |members| {
            for (members.items) |m| {
                const field_name = (m.object.get("name") orelse continue).string;
                if (seen_names.contains(field_name)) continue;

                const idt = m.object.get("idlType") orelse continue;
                const generic = (idt.object.get("generic") orelse continue).string;
                // Skip arrays/promises/sequences
                if (generic.len > 0) continue;
                const is_union = (idt.object.get("union") orelse continue).bool;
                if (is_union) continue;
                const nullable = (idt.object.get("nullable") orelse continue).bool;
                const raw_type = idt.object.get("idlType") orelse continue;
                if (raw_type != .string) continue;

                const zig_type = idlToZig(raw_type.string, nullable) orelse continue;

                try seen_names.put(a, field_name, {});
                const snake = try camelToSnake(a, field_name);
                try fields.append(a, .{ .name = snake, .js_name = field_name, .zig_type = zig_type });
            }
        }
        current = raw_inheritance.get(iname);
        // Break cycles
        if (current != null and std.mem.eql(u8, current.?, name)) break;
    }

    try out.put(a, name, .{
        .name = try a.dupe(u8, name),
        .fields = fields,
    });
}
