const std = @import("std");
const Allocator = std.mem.Allocator;
const Node = std.zig.Ast.Node;

const Parse = @import("../Parse.zig");
const Span = Parse.Span;
const Code = Parse.Code;
const Element = Parse.Element;
const Attribute = Parse.Attribute;

pub const elements = @import("elements.zig");
pub const builtins = @import("builtins.zig");

pub const Severity = enum { err, warning };

// Lines and columns are zero-based, columns in bytes.
pub const Diagnostic = struct {
    message: []const u8,
    start_line: u32,
    start_column: u32,
    end_line: u32,
    end_column: u32,
    severity: Severity,
};

pub const DiagnosticList = struct {
    items: []const Diagnostic,
    allocator: Allocator,

    pub fn hasErrors(self: DiagnosticList) bool {
        for (self.items) |d| {
            if (d.severity == .err) return true;
        }
        return false;
    }

    pub fn deinit(self: *DiagnosticList) void {
        for (self.items) |d| self.allocator.free(d.message);
        self.allocator.free(self.items);
    }
};

pub fn validate(gpa: Allocator, tree: *const Parse) Allocator.Error!DiagnosticList {
    var arena_instance: std.heap.ArenaAllocator = .init(gpa);
    defer arena_instance.deinit();

    var checker: Checker = .{ .gpa = gpa, .arena = arena_instance.allocator(), .tree = tree };
    errdefer {
        for (checker.list.items) |d| gpa.free(d.message);
        checker.list.deinit(gpa);
    }
    for (tree.errors) |e| try checker.report(.err, e.span, "{s}", .{e.message});
    if (tree.errors.len == 0) {
        for (tree.elements) |element| try checker.checkElement(element);
        try checker.checkVisibility();
    }
    return .{ .items = try checker.list.toOwnedSlice(gpa), .allocator = gpa };
}

const Checker = struct {
    gpa: Allocator,
    arena: Allocator,
    tree: *const Parse,
    list: std.ArrayList(Diagnostic) = .empty,
    ids: std.StringHashMapUnmanaged(void) = .empty,
    // Top-level functions and constants of the file.
    functions: std.StringHashMapUnmanaged(Node.Index) = .empty,
    aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    reported: std.StringHashMapUnmanaged(void) = .empty,

    const Error = Allocator.Error;

    fn report(c: *Checker, severity: Severity, span: Span, comptime fmt: []const u8, args: anytype) Error!void {
        const message = try c.gpa.print(fmt, args);
        errdefer c.gpa.free(message);
        const start = c.tree.position(span.start);
        const end = c.tree.position(span.end);
        try c.list.append(c.gpa, .{
            .message = message,
            .start_line = start.line,
            .start_column = start.column,
            .end_line = end.line,
            .end_column = end.column,
            .severity = severity,
        });
    }

    fn checkElement(c: *Checker, element: *const Element) Error!void {
        if (element.kind == .fragment) return;
        const name = c.tree.text(element.name);
        const is_html = !elements.isCustomOrComponent(name);
        if (is_html) {
            if (elements.isDeprecated(name)) {
                try c.report(.err, element.name, "'{s}' is deprecated and unsupported", .{name});
            } else if (!elements.isKnown(name)) {
                try c.report(.err, element.name, "'{s}' is not a valid HTML element", .{name});
            } else if (element.kind == .self_closing and !elements.isVoid(name) and !elements.isSvg(name)) {
                try c.report(.err, element.name, "HTML elements can't self-close", .{});
            }
        }
        try c.checkAttributes(element, is_html);
        if (is_html and elements.isVoid(name)) {
            if (element.close) |close| try c.report(.err, close.name, "void elements have no end tag", .{});
        }
    }

    fn checkAttributes(c: *Checker, element: *const Element, is_html: bool) Error!void {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (element.attributes) |attribute| {
            const name = c.tree.text(attribute.name);
            switch (attribute.kind) {
                .shorthand, .spread => continue,
                .builtin_shorthand => {
                    if (!builtins.isKnownShorthand(name)) {
                        try c.report(.err, attribute.name, "unknown ZX builtin attribute '@{s}'", .{name});
                    }
                    continue;
                },
                .builtin => try c.checkBuiltin(attribute, name),
                .regular => {},
            }

            if ((try seen.getOrPut(c.arena, name)).found_existing) {
                try c.report(.warning, attribute.name, "duplicate attribute '{s}'", .{name});
                continue;
            }

            // A component's `id` is a prop, and an expression is not known until it runs.
            if (!is_html or attribute.value != .string or !std.ascii.eqlIgnoreCase(name, "id")) continue;
            const id = std.mem.trim(u8, c.tree.text(attribute.value.string), "\"'");
            if (id.len > 0 and (try c.ids.getOrPut(c.arena, id)).found_existing) {
                try c.report(.warning, attribute.value.string, "duplicate id '{s}'", .{id});
            }
        }
    }

    fn checkBuiltin(c: *Checker, attribute: Attribute, name: []const u8) Error!void {
        const has_value = attribute.value != .none;
        if (std.ascii.eqlIgnoreCase(name, "@rendering")) {
            try c.report(.err, attribute.name, "'@rendering' was replaced by '@client'", .{});
        } else if (!builtins.isKnown(name)) {
            try c.report(.err, attribute.name, "unknown ZX builtin attribute '{s}'", .{name});
        } else if (builtins.isFlag(name) and has_value) {
            try c.report(.err, attribute.name, "'{s}' takes no value", .{name});
        } else if (!builtins.isFlag(name) and !has_value) {
            try c.report(.err, attribute.name, "'{s}' needs a value", .{name});
        }
    }

    // What the compiler requires, checked within the file: `@client` components are imported
    // by the generated `__$app.zig`, and server handlers are registered from `pub` declarations.
    fn checkVisibility(c: *Checker) Error!void {
        const root = c.tree.root;
        const ast = &root.ast;
        for (ast.rootDecls()) |node| {
            if (ast.nodeTag(node) == .fn_decl) {
                var buffer: [1]Node.Index = undefined;
                const name = ast.fullFnProto(&buffer, node).?.name_token orelse continue;
                try c.functions.put(c.arena, ast.tokenSlice(name), node);
            } else if (ast.fullVarDecl(node)) |decl| {
                const value = decl.ast.init_node.unwrap() orelse continue;
                try c.aliases.put(c.arena, ast.tokenSlice(decl.ast.mut_token + 1), root.nodeText(value));
            }
        }
        if (c.functions.count() == 0) return;

        for (c.tree.elements) |element| {
            for (element.attributes) |attribute| try c.checkAttributeVisibility(element, attribute);
        }
        for (c.tree.codes) |code| {
            for (0..code.ast.nodes.len) |i| {
                var buffer: [1]Node.Index = undefined;
                const call = code.ast.fullCall(&buffer, @fromBackingInt(@intCast(i))) orelse continue;
                if (call.ast.params.len == 0 or code.ast.nodeTag(call.ast.fn_expr) != .field_access) continue;
                const method = code.ast.tokenSlice(code.ast.nodeData(call.ast.fn_expr).node_and_token[1]);
                if (!std.mem.eql(u8, method, "bind") and !std.mem.eql(u8, method, "action")) continue;
                try c.checkHandler(code, call.ast.params[0], false);
            }
        }
    }

    fn checkAttributeVisibility(c: *Checker, element: *const Element, attribute: Attribute) Error!void {
        const name = c.tree.text(attribute.name);
        switch (attribute.kind) {
            .builtin => {
                if (!std.mem.eql(u8, name, "@client")) return;
                const component = c.tree.text(element.name);
                const function = c.functions.get(component) orelse return;
                if (c.isPub(function)) return;
                try c.report(.err, element.name, "'{s}' is a @client component and must be `pub`", .{component});
            },
            .regular => {
                const is_action = std.mem.eql(u8, name, "action");
                if (attribute.value != .expr or (!is_action and !std.mem.startsWith(u8, name, "on"))) return;
                const code = attribute.value.expr.code;
                if (code.expr()) |node| try c.checkHandler(code, node, is_action);
            },
            else => {},
        }
    }

    fn isPub(c: *const Checker, function: Node.Index) bool {
        var buffer: [1]Node.Index = undefined;
        return c.tree.root.ast.fullFnProto(&buffer, function).?.visib_token != null;
    }

    // `handler` or `&handler`, passed to an event attribute, `bind` or `action`.
    fn checkHandler(c: *Checker, code: *const Code, node: Node.Index, is_form_action: bool) Error!void {
        const name_node = if (code.ast.nodeTag(node) == .address_of) code.ast.nodeData(node).node else node;
        if (code.ast.nodeTag(name_node) != .identifier) return;
        const name = code.nodeText(name_node);
        const function = c.functions.get(name) orelse return;
        if (c.isPub(function) or !c.isServerHandler(function, is_form_action)) return;
        if ((try c.reported.getOrPut(c.arena, name)).found_existing) return;

        var buffer: [1]Node.Index = undefined;
        const name_token = c.tree.root.ast.fullFnProto(&buffer, function).?.name_token.?;
        try c.report(.err, c.tree.root.tokenSpan(name_token), "server handler '{s}' must be `pub` to be registered", .{name});
    }

    // Mirrors `zx.server.handlers.kind` from the signature's text: a `void` function whose first
    // parameter is a server Action/Event, or form data followed only by bound states. A typed
    // `fn (T) void` passed straight to `action={}` is a server form action too.
    fn isServerHandler(c: *const Checker, function: Node.Index, is_form_action: bool) bool {
        const root = c.tree.root;
        var buffer: [1]Node.Index = undefined;
        const proto = root.ast.fullFnProto(&buffer, function).?;
        const return_type = proto.ast.return_type.unwrap() orelse return false;
        if (!std.mem.eql(u8, root.nodeText(return_type), "void")) return false;

        var params = proto.iterate(&root.ast);
        const event = c.paramType(params.next() orelse return false) orelse return false;
        if (std.mem.endsWith(u8, event, "server.Action")) return true;
        // `server.Event`, `server.Event.Keyboard` or `server.Event.Of(T)`.
        if (std.mem.cut(u8, event, "server.Event")) |parts| {
            if (parts[1].len == 0 or parts[1][0] == '.') return true;
        }
        if (std.mem.find(u8, event, "client.") != null or
            std.mem.endsWith(u8, event, "Event") or
            std.mem.endsWith(u8, event, "Action")) return false;

        var has_state = false;
        while (params.next()) |param| {
            const state = c.paramType(param) orelse return false;
            if (std.mem.find(u8, state, "zx.State") == null) return false;
            has_state = true;
        }
        return has_state or is_form_action;
    }

    // Without pointers, and with `const Action = zx.server.Action;` resolved.
    fn paramType(c: *const Checker, param: std.zig.Ast.full.FnProto.Param) ?[]const u8 {
        const text = std.mem.trimStart(u8, c.tree.root.nodeText(param.type_expr orelse return null), "*");
        return std.mem.trimStart(u8, c.aliases.get(text) orelse text, "*");
    }
};
