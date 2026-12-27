/// A connection to one language server: its lifecycle, open documents and pending requests.
/// Messages go out through `Options.send` and come in through `receive`, without their
/// `Content-Length` headers; what the server says on its own goes to `Handler`.
const Client = @This();

const std = @import("std");
const lsp = @import("lsp");
const types = lsp.types;
const Document = @import("Document.zig");
const uri_eql = @import("uri.zig").eql;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

gpa: Allocator,
options: Options,
state: State = .stopped,
// How positions count characters, agreed on by `initialize`.
encoding: lsp.offsets.Encoding = .@"utf-16",
capabilities: types.ServerCapabilities = .{},
server: ?types.ServerInfo = null,
// What the server said of itself.
about: std.heap.ArenaAllocator,
documents: std.ArrayList(*Document) = .empty,
pending: std.AutoArrayHashMapUnmanaged(i64, Pending) = .empty,
// Methods registered while running, by registration id.
registered: std.array_hash_map.String([]const u8) = .empty,
next_id: i64 = 1,

pub const State = enum { stopped, starting, ready, stopping };

pub const Options = struct {
    ctx: ?*anyopaque = null,
    // One JSON-RPC message, only valid during the call. May call `receive` before it returns.
    // After an error the server may have missed edits, so call `disconnected`.
    send: *const fn (ctx: ?*anyopaque, message: []const u8) anyerror!void,
    handler: Handler = .{},
    name: []const u8 = "ziex",
    version: ?[]const u8 = null,
    process_id: ?i32 = null,
    root_uri: ?[]const u8 = null,
    root_name: []const u8 = "workspace",
    // What the editor can do; `general.positionEncodings` is filled in.
    capabilities: types.ClientCapabilities = .{},
    initialization_options: ?Value = null,
};

// All are optional, with `Options.ctx` as their first argument. What they're given is only
// valid during the call; what they return is allocated in `arena`.
pub const Handler = struct {
    // The server can be asked things from here on.
    ready: ?*const fn (?*anyopaque, *Client) void = null,
    // For the text as it is now; those of an older one are left out.
    diagnostics: ?*const fn (?*anyopaque, *const Document, []const types.Diagnostic) void = null,
    // For documents that aren't open.
    other_diagnostics: ?*const fn (?*anyopaque, types.publish_diagnostics.Params) void = null,
    // Shown to the user, or only logged.
    message: ?*const fn (?*anyopaque, Severity, []const u8, shown: bool) void = null,
    // The index of the action chosen.
    ask: ?*const fn (?*anyopaque, Severity, []const u8, actions: []const []const u8) ?usize = null,
    progress: ?*const fn (?*anyopaque, types.ProgressParams) void = null,
    configuration: ?*const fn (?*anyopaque, arena: Allocator, types.workspace.configuration.Item) Value = null,
    // Whether it was applied.
    applyEdit: ?*const fn (?*anyopaque, *Client, types.WorkspaceEdit) bool = null,
    showDocument: ?*const fn (?*anyopaque, *Client, uri: []const u8, external: bool, ?types.Range) bool = null,
    // What was asked for is out of date and should be asked again.
    refresh: ?*const fn (?*anyopaque, Refresh) void = null,
};

pub const Severity = enum { @"error", warning, info, log, debug };

pub const Refresh = enum { semantic_tokens, diagnostics, inlay_hints, code_lenses, inline_values, folding_ranges };

pub const Failure = struct { code: i64, message: []const u8 };

pub fn Reply(comptime method: []const u8) type {
    return union(enum) {
        // Only valid during the call.
        ok: lsp.ResultType(method),
        failed: Failure,
        // By `cancel`, or because the server went away.
        cancelled,
    };
}

const Raw = union(enum) { ok: Value, failed: Failure, cancelled };

const Pending = struct {
    ctx: *anyopaque,
    done: *const fn (*anyopaque, Allocator, Raw) void,
};

pub fn init(gpa: Allocator, options: Options) Client {
    return .{ .gpa = gpa, .options = options, .about = .init(gpa) };
}

// Pending requests are cancelled.
pub fn deinit(self: *Client) void {
    self.disconnected();
    for (self.documents.items) |d| {
        d.deinit();
        self.gpa.destroy(d);
    }
    self.documents.deinit(self.gpa);
    self.pending.deinit(self.gpa);
    self.registered.deinit(self.gpa);
    self.about.deinit();
}

// --- Lifecycle --- //

pub fn start(self: *Client) !void {
    if (self.state != .stopped) return error.AlreadyStarted;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const o = self.options;
    var capabilities = o.capabilities;
    var general = capabilities.general orelse types.ClientCapabilities.General{};
    general.positionEncodings = &.{ .@"utf-8", .@"utf-16", .@"utf-32" };
    capabilities.general = general;
    const folders: []const types.workspace.Folder = if (o.root_uri) |uri| &.{.{ .uri = uri, .name = o.root_name }} else &.{};
    self.state = .starting;
    errdefer self.state = .stopped;
    // Null has to be written for the process and root.
    try self.requestRaw("initialize", try toValue(arena, .{
        .processId = if (o.process_id) |id| Value{ .integer = id } else .null,
        .clientInfo = types.ClientInfo{ .name = o.name, .version = o.version },
        .rootUri = if (o.root_uri) |uri| Value{ .string = uri } else .null,
        .capabilities = capabilities,
        .initializationOptions = o.initialization_options,
        .workspaceFolders = folders,
    }), self, struct {
        fn done(client: *Client, _: Allocator, raw: Raw) void {
            client.initialized(raw) catch |err| client.say(.@"error", @errorName(err));
        }
    }.done);
}

fn initialized(self: *Client, raw: Raw) !void {
    switch (raw) {
        .cancelled => return,
        .failed => |f| {
            self.state = .stopped;
            return self.say(.@"error", f.message);
        },
        .ok => |value| {
            errdefer self.state = .stopped;
            _ = self.about.reset(.retain_capacity);
            const arena = self.about.allocator();
            // Its strings belong to the message, so they're copied.
            const result = try std.json.parseFromValueLeaky(types.InitializeResult, arena, try clone(arena, value), .{ .ignore_unknown_fields = true });
            self.capabilities = result.capabilities;
            self.server = result.serverInfo;
            self.encoding = if (result.capabilities.positionEncoding) |e| switch (e) {
                .@"utf-8" => .@"utf-8",
                .@"utf-16" => .@"utf-16",
                .@"utf-32" => .@"utf-32",
                .custom_value => return error.UnknownPositionEncoding,
            } else .@"utf-16";
        },
    }
    self.state = .ready;
    try self.notifyRaw("initialized", .{ .object = .empty });
    for (self.documents.items) |d| try self.sendOpen(d);
    if (self.options.handler.ready) |f| f(self.options.ctx, self);
}

// `shutdown`, then `exit` once the server agrees.
pub fn stop(self: *Client) !void {
    if (self.state != .ready) return self.disconnected();
    self.cancelAll();
    self.state = .stopping;
    try self.requestRaw("shutdown", null, self, struct {
        fn done(client: *Client, _: Allocator, raw: Raw) void {
            if (raw == .cancelled) return;
            client.notifyRaw("exit", null) catch {};
            client.disconnected();
        }
    }.done);
}

// The server is gone. `start` begins again with the documents still open.
pub fn disconnected(self: *Client) void {
    self.state = .stopped;
    self.cancelAll();
    for (self.registered.keys(), self.registered.values()) |id, method| {
        self.gpa.free(id);
        self.gpa.free(method);
    }
    self.registered.clearRetainingCapacity();
    self.capabilities = .{};
    self.server = null;
    for (self.documents.items) |d| {
        d.opened = false;
        d.forget();
    }
}

fn cancelAll(self: *Client) void {
    while (self.pending.pop()) |p| p.value.done(p.value.ctx, self.gpa, .cancelled);
}

// --- Documents --- //

pub fn document(self: *const Client, uri: []const u8) ?*Document {
    for (self.documents.items) |d| if (uri_eql(d.uri, uri)) return d;
    return null;
}

// Can be done before the server is ready, which is told then. Stays put until `close`.
pub fn open(self: *Client, uri: []const u8, language: []const u8, text: []const u8) !*Document {
    if (self.document(uri) != null) return error.AlreadyOpen;
    const d = try self.gpa.create(Document);
    errdefer self.gpa.destroy(d);
    d.* = try .init(self.gpa, uri, language, text);
    errdefer d.deinit();
    try self.documents.append(self.gpa, d);
    errdefer _ = self.documents.pop();
    if (self.state == .ready) try self.sendOpen(d);
    return d;
}

fn sendOpen(self: *Client, d: *Document) !void {
    d.forget();
    d.version += 1;
    if (self.sync().open) try self.notify("textDocument/didOpen", .{ .textDocument = .{
        .uri = d.uri,
        .languageId = .{ .custom_value = d.language },
        .version = d.version,
        .text = d.text.items,
    } });
    d.opened = true;
}

pub fn close(self: *Client, d: *Document) !void {
    const i = std.mem.findScalar(*Document, self.documents.items, d) orelse return;
    _ = self.documents.swapRemove(i);
    defer {
        d.deinit();
        self.gpa.destroy(d);
    }
    if (d.opened and self.state == .ready and self.sync().open)
        try self.notify("textDocument/didClose", .{ .textDocument = .{ .uri = d.uri } });
}

// Told to the server by the next `flush` or request, so quick typing is one message.
pub fn edit(self: *Client, d: *Document, edits: []const Document.Edit) !void {
    try d.edit(edits, self.encoding);
    // A server that isn't ready gets the whole text when it is.
    if (!d.opened) d.forget();
}

pub fn flush(self: *Client, d: *Document) !void {
    if (d.unsent.items.len == 0 or !d.opened) return;
    // Taken first, as answers may come while sending.
    var unsent = d.unsent;
    d.unsent = .empty;
    defer {
        for (unsent.items) |u| self.gpa.free(u.text);
        unsent.deinit(self.gpa);
    }
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Event = types.TextDocument.ContentChangeEvent;
    const events: []const Event = switch (self.sync().change) {
        .Incremental => blk: {
            const list = try arena.alloc(Event, unsent.items.len);
            for (list, unsent.items) |*e, u| e.* = .{ .text_document_content_change_partial = .{ .range = u.range, .text = u.text } };
            break :blk list;
        },
        .Full => try arena.dupe(Event, &.{.{ .text_document_content_change_whole_document = .{ .text = d.text.items } }}),
        else => return,
    };
    d.version += 1;
    try self.notify("textDocument/didChange", .{ .textDocument = .{ .uri = d.uri, .version = d.version }, .contentChanges = events });
}

pub fn flushAll(self: *Client) !void {
    for (self.documents.items) |d| try self.flush(d);
}

pub fn saved(self: *Client, d: *Document) !void {
    const save = self.sync().save orelse return;
    if (!d.opened or self.state != .ready) return;
    try self.flush(d);
    try self.notify("textDocument/didSave", .{ .textDocument = .{ .uri = d.uri }, .text = if (save.text) d.text.items else null });
}

const Sync = struct { open: bool = false, change: types.TextDocument.SyncKind = .None, save: ?struct { text: bool } = null };

fn sync(self: *const Client) Sync {
    return switch (self.capabilities.textDocumentSync orelse return .{}) {
        // The older form is for servers that want to know of everything.
        .text_document_sync_kind => |kind| .{ .open = kind != .None, .change = kind, .save = if (kind != .None) .{ .text = false } else null },
        .text_document_sync_options => |o| .{
            .open = o.openClose orelse false,
            .change = o.change orelse .None,
            .save = if (o.save) |s| switch (s) {
                .bool => |on| if (on) .{ .text = false } else null,
                .save_options => |so| .{ .text = so.includeText orelse false },
            } else null,
        },
    };
}

// --- Asking --- //

// Calls `done(ctx, reply)` once, unless this fails. `ctx` is a pointer.
pub fn request(
    self: *Client,
    comptime method: []const u8,
    params: lsp.ParamsType(method),
    ctx: anytype,
    comptime done: fn (@TypeOf(ctx), Reply(method)) void,
) !i64 {
    if (self.state != .ready) return error.NotReady;
    // Answers are about the text as it is now.
    try self.flushAll();
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const id = self.next_id;
    const value: ?Value = if (@TypeOf(params) == void) null else try toValue(arena_state.allocator(), params);
    try self.requestRaw(method, value, ctx, struct {
        fn typed(c: @TypeOf(ctx), arena: Allocator, raw: Raw) void {
            done(c, switch (raw) {
                .cancelled => .cancelled,
                .failed => |f| .{ .failed = f },
                .ok => |v| if (comptime lsp.ResultType(method) == void or lsp.ResultType(method) == ?void) .{ .ok = {} } else if (std.json.parseFromValueLeaky(lsp.ResultType(method), arena, v, .{ .ignore_unknown_fields = true })) |result|
                    .{ .ok = result }
                else |err|
                    .{ .failed = .{ .code = @backingInt(lsp.JsonRPCMessage.Response.Error.Code.parse_error), .message = @errorName(err) } },
            });
        }
    }.typed);
    return id;
}

// `done` is told right away, and an answer that still comes is dropped.
pub fn cancel(self: *Client, id: i64) void {
    const p = self.pending.fetchOrderedRemove(id) orelse return;
    self.notify("$/cancelRequest", .{ .id = .{ .number = id } }) catch {};
    p.value.done(p.value.ctx, self.gpa, .cancelled);
}

pub fn notify(self: *Client, comptime method: []const u8, params: lsp.ParamsType(method)) !void {
    if (@TypeOf(params) == void) return self.notifyRaw(method, null);
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    try self.notifyRaw(method, try toValue(arena_state.allocator(), params));
}

fn requestRaw(self: *Client, method: []const u8, params: ?Value, ctx: anytype, comptime done: fn (@TypeOf(ctx), Allocator, Raw) void) !void {
    const id = self.next_id;
    self.next_id += 1;
    try self.pending.put(self.gpa, id, .{ .ctx = @ptrCast(ctx), .done = struct {
        fn call(p: *anyopaque, arena: Allocator, raw: Raw) void {
            done(@ptrCast(@alignCast(p)), arena, raw);
        }
    }.call });
    // The answer may come while sending, even if that then fails.
    self.write(.{ .request = .{ .id = .{ .number = id }, .method = method, .params = params } }) catch |err| {
        if (self.pending.orderedRemove(id)) return err;
    };
}

fn notifyRaw(self: *Client, method: []const u8, params: ?Value) !void {
    return self.write(.{ .notification = .{ .method = method, .params = params } });
}

fn write(self: *Client, message: lsp.JsonRPCMessage) !void {
    const bytes = try std.json.Stringify.valueAlloc(self.gpa, message, .{ .emit_null_optional_fields = false });
    defer self.gpa.free(bytes);
    return self.options.send(self.options.ctx, bytes);
}

fn toValue(arena: Allocator, params: anytype) !Value {
    const bytes = try std.json.Stringify.valueAlloc(arena, params, .{ .emit_null_optional_fields = false });
    return std.json.parseFromSliceLeaky(Value, arena, bytes, .{});
}

fn clone(arena: Allocator, value: Value) !Value {
    const bytes = try std.json.Stringify.valueAlloc(arena, value, .{});
    return std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .allocate = .alloc_always });
}

// Whether the server answers `method`, from the start or since registering it.
pub fn supports(self: *const Client, comptime method: []const u8) bool {
    for (self.registered.values()) |m| if (std.mem.eql(u8, m, method)) return true;
    const c = &self.capabilities;
    if (comptime std.mem.eql(u8, method, "completionItem/resolve")) return if (c.completionProvider) |p| p.resolveProvider orelse false else false;
    if (comptime std.mem.eql(u8, method, "textDocument/prepareRename")) return if (c.renameProvider) |p| p == .rename_options and (p.rename_options.prepareProvider orelse false) else false;
    const provider = @field(c, providers.get(method) orelse @compileError("unknown to `supports`: " ++ method)) orelse return false;
    if (@typeInfo(@TypeOf(provider)) == .@"union" and @hasField(@TypeOf(provider), "bool")) return provider != .bool or provider.bool;
    return true;
}

const providers = std.StaticStringMap([]const u8).initComptime(.{
    .{ "textDocument/codeAction", "codeActionProvider" },
    .{ "textDocument/completion", "completionProvider" },
    .{ "textDocument/declaration", "declarationProvider" },
    .{ "textDocument/definition", "definitionProvider" },
    .{ "textDocument/documentHighlight", "documentHighlightProvider" },
    .{ "textDocument/documentSymbol", "documentSymbolProvider" },
    .{ "textDocument/foldingRange", "foldingRangeProvider" },
    .{ "textDocument/formatting", "documentFormattingProvider" },
    .{ "textDocument/hover", "hoverProvider" },
    .{ "textDocument/implementation", "implementationProvider" },
    .{ "textDocument/inlayHint", "inlayHintProvider" },
    .{ "textDocument/rangeFormatting", "documentRangeFormattingProvider" },
    .{ "textDocument/references", "referencesProvider" },
    .{ "textDocument/rename", "renameProvider" },
    .{ "textDocument/selectionRange", "selectionRangeProvider" },
    .{ "textDocument/semanticTokens/full", "semanticTokensProvider" },
    .{ "textDocument/signatureHelp", "signatureHelpProvider" },
    .{ "textDocument/typeDefinition", "typeDefinitionProvider" },
    .{ "workspace/executeCommand", "executeCommandProvider" },
    .{ "workspace/symbol", "workspaceSymbolProvider" },
});

// --- Listening --- //

// One message from the server.
pub fn receive(self: *Client, message: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    switch (try std.json.parseFromSliceLeaky(lsp.JsonRPCMessage, arena, message, .{ .ignore_unknown_fields = true })) {
        .response => |r| {
            const id = switch (r.id orelse return) {
                .number => |n| n,
                .string => return,
            };
            // Cancelled ones are answered too.
            const p = self.pending.fetchOrderedRemove(id) orelse return;
            p.value.done(p.value.ctx, arena, switch (r.result_or_error) {
                .result => |v| .{ .ok = v orelse .null },
                .@"error" => |e| .{ .failed = .{ .code = @backingInt(e.code), .message = e.message } },
            });
        },
        .notification => |n| try self.hear(arena, n.method, n.params orelse .null),
        .request => |r| {
            const result = self.answer(arena, r.method, r.params orelse .null) catch |err| {
                const known = err != error.MethodNotFound;
                return self.write(.{ .response = .{ .id = r.id, .result_or_error = .{ .@"error" = .{
                    .code = if (!known) .method_not_found else if (err == error.OutOfMemory) .internal_error else .invalid_params,
                    .message = if (known) @errorName(err) else r.method,
                } } } });
            };
            try self.write(.{ .response = .{ .id = r.id, .result_or_error = .{ .result = result } } });
        },
    }
}

fn parse(comptime T: type, arena: Allocator, params: Value) !T {
    return std.json.parseFromValueLeaky(T, arena, params, .{ .ignore_unknown_fields = true });
}

const Heard = enum { @"textDocument/publishDiagnostics", @"window/logMessage", @"window/showMessage", @"$/progress" };

fn hear(self: *Client, arena: Allocator, method: []const u8, params: Value) !void {
    const h = self.options.handler;
    const ctx = self.options.ctx;
    // Others may be ignored.
    switch (std.meta.stringToEnum(Heard, method) orelse return) {
        .@"textDocument/publishDiagnostics" => {
            const p = try parse(types.publish_diagnostics.Params, arena, params);
            const d = self.document(p.uri) orelse {
                if (h.other_diagnostics) |f| f(ctx, p);
                return;
            };
            // New ones come once the server knows of the edits since.
            if (d.unsent.items.len > 0) return;
            if (p.version) |v| if (v < d.version) return;
            if (h.diagnostics) |f| f(ctx, d, p.diagnostics);
        },
        .@"window/logMessage", .@"window/showMessage" => |m| {
            const p = try parse(struct { type: types.window.MessageType, message: []const u8 }, arena, params);
            if (h.message) |f| f(ctx, severity(p.type), p.message, m == .@"window/showMessage");
        },
        .@"$/progress" => if (h.progress) |f| f(ctx, try parse(types.ProgressParams, arena, params)),
    }
}

const Asked = enum {
    @"workspace/configuration",
    @"workspace/applyEdit",
    @"workspace/workspaceFolders",
    @"client/registerCapability",
    @"client/unregisterCapability",
    @"window/workDoneProgress/create",
    @"window/showMessageRequest",
    @"window/showDocument",
    @"workspace/semanticTokens/refresh",
    @"workspace/diagnostic/refresh",
    @"workspace/inlayHint/refresh",
    @"workspace/codeLens/refresh",
    @"workspace/inlineValue/refresh",
    @"workspace/foldingRange/refresh",
};

fn answer(self: *Client, arena: Allocator, method: []const u8, params: Value) !Value {
    const h = self.options.handler;
    const ctx = self.options.ctx;
    const refresh: Refresh = switch (std.meta.stringToEnum(Asked, method) orelse return error.MethodNotFound) {
        .@"workspace/configuration" => {
            const p = try parse(types.workspace.configuration.Params, arena, params);
            var out: std.json.Array = .init(arena);
            for (p.items) |item| try out.append(if (h.configuration) |f| f(ctx, arena, item) else .null);
            return .{ .array = out };
        },
        .@"workspace/applyEdit" => {
            const p = try parse(types.workspace.apply_workspace_edit.Params, arena, params);
            const applied = if (h.applyEdit) |f| f(ctx, self, p.edit) else false;
            return toValue(arena, types.workspace.apply_workspace_edit.Result{ .applied = applied });
        },
        .@"workspace/workspaceFolders" => {
            const uri = self.options.root_uri orelse return .null;
            return toValue(arena, [_]types.workspace.Folder{.{ .uri = uri, .name = self.options.root_name }});
        },
        .@"client/registerCapability" => {
            const p = try parse(types.Registration.Params, arena, params);
            for (p.registrations) |r| {
                self.unregister(r.id);
                const id = try self.gpa.dupe(u8, r.id);
                errdefer self.gpa.free(id);
                const name = try self.gpa.dupe(u8, r.method);
                errdefer self.gpa.free(name);
                try self.registered.put(self.gpa, id, name);
            }
            return .null;
        },
        .@"client/unregisterCapability" => {
            // The protocol itself misspells it.
            const p = try parse(struct { unregisterations: []const struct { id: []const u8 } }, arena, params);
            for (p.unregisterations) |r| self.unregister(r.id);
            return .null;
        },
        .@"window/workDoneProgress/create" => return .null,
        .@"window/showMessageRequest" => {
            const p = try parse(struct { type: types.window.MessageType, message: []const u8, actions: ?[]const struct { title: []const u8 } = null }, arena, params);
            const actions = p.actions orelse &.{};
            const f = h.ask orelse {
                if (h.message) |m| m(ctx, severity(p.type), p.message, true);
                return .null;
            };
            const titles = try arena.alloc([]const u8, actions.len);
            for (titles, actions) |*t, a| t.* = a.title;
            const chosen = f(ctx, severity(p.type), p.message, titles) orelse return .null;
            return toValue(arena, .{ .title = titles[chosen] });
        },
        .@"window/showDocument" => {
            const p = try parse(types.window.show_document.Params, arena, params);
            const shown = if (h.showDocument) |f| f(ctx, self, p.uri, p.external orelse false, p.selection) else false;
            return toValue(arena, .{ .success = shown });
        },
        .@"workspace/semanticTokens/refresh" => .semantic_tokens,
        .@"workspace/diagnostic/refresh" => .diagnostics,
        .@"workspace/inlayHint/refresh" => .inlay_hints,
        .@"workspace/codeLens/refresh" => .code_lenses,
        .@"workspace/inlineValue/refresh" => .inline_values,
        .@"workspace/foldingRange/refresh" => .folding_ranges,
    };
    if (h.refresh) |f| f(ctx, refresh);
    return .null;
}

fn unregister(self: *Client, id: []const u8) void {
    const old = self.registered.fetchOrderedRemove(id) orelse return;
    self.gpa.free(old.key);
    self.gpa.free(old.value);
}

fn severity(t: types.window.MessageType) Severity {
    return switch (t) {
        .Error => .@"error",
        .Warning => .warning,
        .Info => .info,
        .Debug => .debug,
        else => .log,
    };
}

fn say(self: *Client, s: Severity, message: []const u8) void {
    if (self.options.handler.message) |f| f(self.options.ctx, s, message, true);
}
