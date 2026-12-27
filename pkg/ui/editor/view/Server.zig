/// A language server for any number of buffers: keeps it up with their text, shows its
/// problems and highlighting, and answers what their views ask.
const Server = @This();

const std = @import("std");
const core = @import("core");
const lsp = @import("lsp_client");
const dom = @import("dom.zig");
const features = @import("features.zig");
const View = @import("View.zig");
const Buffer = @import("Buffer.zig");
const types = lsp.types;
const results = lsp.results;
const Change = core.Model.Change;
const Allocator = std.mem.Allocator;
const Feature = features.Feature;
const gpa = dom.gpa;

pub const Options = struct {
    ctx: ?*anyopaque = null,
    // One message for the server, only valid during the call. Must not suspend.
    send: *const fn (?*anyopaque, *Server, message: []const u8) anyerror!void,
    root_uri: ?[]const u8 = null,
    initialization_options: ?std.json.Value = null,
    // For edits to files that aren't attached: attaches and returns it, if it can be changed.
    load: ?*const fn (?*anyopaque, *Server, uri: []const u8) ?*Buffer = null,
    // Which problems to show; all of them by default.
    keep: ?*const fn (?*anyopaque, *const Buffer, message: []const u8) bool = null,
};

const File = struct {
    server: *Server,
    buffer: *Buffer,
    doc: *lsp.Document,
    timer: dom.Timer(File, sync) = .{},
    // Semantic tokens as last sent, which the server may only send changes to.
    data: []u32 = &.{},
    result_id: ?[]const u8 = null,
    stale: bool = true,
    asking: bool = false,

    fn sync(self: *File) void {
        self.server.refresh(self);
    }

    fn forget(self: *File) void {
        gpa.free(self.data);
        self.data = &.{};
        if (self.result_id) |id| gpa.free(id);
        self.result_id = null;
    }
};

client: lsp.Client,
options: Options,
files: std.ArrayList(*File) = .empty,
// The actions last offered, as the server sent them.
actions: std.ArrayList([]const u8) = .empty,
actions_for: u32 = 0,
// The completions that can be asked more about, the same way.
items: std.ArrayList([]const u8) = .empty,

const quiet_ms = 300;

pub fn create(options: Options) !*Server {
    const self = try gpa.create(Server);
    self.* = .{ .options = options, .client = .init(gpa, .{
        .ctx = self,
        .send = send,
        .root_uri = options.root_uri,
        .initialization_options = options.initialization_options,
        .capabilities = capabilities,
        .handler = .{ .ready = ready, .diagnostics = diagnostics, .applyEdit = applyEdit, .refresh = refreshed, .message = message },
    }) };
    return self;
}

// Buffers are detached, and theirs to destroy.
pub fn destroy(self: *Server) void {
    while (self.files.items.len > 0) self.detach(self.files.items[0].buffer);
    self.files.deinit(gpa);
    self.client.deinit();
    clear(&self.actions);
    self.actions.deinit(gpa);
    clear(&self.items);
    self.items.deinit(gpa);
    gpa.destroy(self);
}

const capabilities: types.ClientCapabilities = .{
    .workspace = .{ .applyEdit = true, .configuration = true, .workspaceFolders = true, .workspaceEdit = .{ .documentChanges = true } },
    .textDocument = .{
        .synchronization = .{ .didSave = true },
        .publishDiagnostics = .{ .versionSupport = true, .tagSupport = .{ .valueSet = &.{ .Unnecessary, .Deprecated } } },
        .completion = .{ .contextSupport = true, .completionItem = .{
            .snippetSupport = true,
            .commitCharactersSupport = true,
            .documentationFormat = &.{ .markdown, .plaintext },
            .deprecatedSupport = true,
            .preselectSupport = true,
            .tagSupport = .{ .valueSet = &.{.Deprecated} },
            .insertReplaceSupport = true,
            .labelDetailsSupport = true,
            .resolveSupport = .{ .properties = &.{ "documentation", "detail", "additionalTextEdits" } },
        } },
        .hover = .{ .contentFormat = &.{ .markdown, .plaintext } },
        .signatureHelp = .{ .contextSupport = true, .signatureInformation = .{
            .documentationFormat = &.{ .markdown, .plaintext },
            .parameterInformation = .{ .labelOffsetSupport = true },
            .activeParameterSupport = true,
        } },
        .definition = .{ .linkSupport = true },
        .typeDefinition = .{ .linkSupport = true },
        .implementation = .{ .linkSupport = true },
        .references = .{},
        .documentSymbol = .{ .hierarchicalDocumentSymbolSupport = true },
        .codeAction = .{
            .codeActionLiteralSupport = .{ .codeActionKind = .{ .valueSet = &.{ .quickfix, .refactor, .source, .@"source.organizeImports", .@"source.fixAll" } } },
            .dataSupport = true,
            .resolveSupport = .{ .properties = &.{"edit"} },
        },
        .formatting = .{},
        .rangeFormatting = .{},
        .rename = .{},
        .semanticTokens = .{
            .requests = .{ .full = .{ .client_semantic_tokens_request_full_delta = .{ .delta = true } } },
            .tokenTypes = &.{ "namespace", "type", "class", "enum", "interface", "struct", "typeParameter", "parameter", "variable", "property", "enumMember", "event", "function", "method", "macro", "keyword", "modifier", "comment", "string", "number", "regexp", "operator", "decorator", "label" },
            .tokenModifiers = &.{ "declaration", "definition", "readonly", "static", "deprecated", "documentation", "defaultLibrary" },
            .formats = &.{.relative},
            .overlappingTokenSupport = false,
            .multilineTokenSupport = true,
            .augmentsSyntaxTokens = true,
        },
    },
};

fn of(ctx: ?*anyopaque) *Server {
    return @ptrCast(@alignCast(ctx.?));
}

fn send(ctx: ?*anyopaque, text: []const u8) anyerror!void {
    const self = of(ctx);
    try self.options.send(self.options.ctx, self, text);
}

fn log(err: anyerror) void {
    if (err != error.NotReady) std.log.warn("language server: {t}", .{err});
}

pub fn start(self: *Server) !void {
    try self.client.start();
}

// After it crashed or a message was lost.
pub fn restart(self: *Server) !void {
    self.client.disconnected();
    for (self.files.items) |f| {
        f.forget();
        f.stale = true;
        f.asking = false;
    }
    try self.client.start();
}

// What the server sent.
pub fn receive(self: *Server, text: []const u8) void {
    self.client.receive(text) catch |err| log(err);
}

fn fileOf(self: *const Server, buffer: *const Buffer) ?*File {
    for (self.files.items) |f| if (f.buffer == buffer) return f;
    return null;
}

// Opens it with the server. Detach it before it's destroyed.
pub fn attach(self: *Server, buffer: *Buffer, language: []const u8) !void {
    if (self.fileOf(buffer) != null) return;
    try self.files.ensureUnusedCapacity(gpa, 1);
    const f = try gpa.create(File);
    errdefer gpa.destroy(f);
    f.* = .{ .server = self, .buffer = buffer, .doc = try self.client.open(buffer.uri, language, buffer.model.text.all()) };
    self.files.appendAssumeCapacity(f);
    buffer.follower = .{ .ctx = f, .changing = changing };
    buffer.provider = .{
        .ctx = self,
        .supports = supports,
        .triggers = triggers,
        .complete = complete,
        .resolve = resolve,
        .hover = hover,
        .signature = signature,
        .find = find,
        .symbols = symbols,
        .rename = rename,
        .actions = askActions,
        .act = act,
        .format = format,
    };
    f.timer.start(f, 0);
}

pub fn detach(self: *Server, buffer: *Buffer) void {
    for (self.files.items, 0..) |f, i| {
        if (f.buffer != buffer) continue;
        _ = self.files.swapRemove(i);
        f.timer.stop();
        f.forget();
        buffer.follower = null;
        buffer.provider = null;
        self.client.close(f.doc) catch |err| log(err);
        gpa.destroy(f);
        return;
    }
}

pub fn saved(self: *Server, buffer: *Buffer) void {
    const f = self.fileOf(buffer) orelse return;
    self.client.saved(f.doc) catch |err| log(err);
}

fn changing(ctx: *anyopaque, _: *Buffer, changes: []const Change) void {
    const f: *File = @ptrCast(@alignCast(ctx));
    const edits = gpa.alloc(lsp.Document.Edit, changes.len) catch return;
    defer gpa.free(edits);
    for (edits, changes) |*e, c| e.* = .{ .from = c.from, .to = c.to, .insert = c.insert };
    f.server.client.edit(f.doc, edits) catch |err| log(err);
    f.stale = true;
    f.timer.start(f, quiet_ms);
}

fn ready(ctx: ?*anyopaque, _: *lsp.Client) void {
    for (of(ctx).files.items) |f| f.timer.start(f, 0);
}

// Once typing pauses: the text for new problems, then its highlighting.
fn refresh(self: *Server, f: *File) void {
    if (self.client.state != .ready) return;
    self.client.flush(f.doc) catch |err| return log(err);
    if (f.stale and !f.asking and f.buffer.view != null) self.askTokens(f) catch |err| log(err);
}

fn refreshed(ctx: ?*anyopaque, what: lsp.Client.Refresh) void {
    if (what != .semantic_tokens) return;
    for (of(ctx).files.items) |f| {
        f.stale = true;
        f.timer.start(f, 0);
    }
}

// For a buffer that is shown again.
pub fn shown(self: *Server, buffer: *Buffer) void {
    const f = self.fileOf(buffer) orelse return;
    if (f.stale) f.timer.start(f, 0);
}

fn message(_: ?*anyopaque, severity: lsp.Client.Severity, text: []const u8, _: bool) void {
    switch (severity) {
        .@"error" => std.log.warn("language server: {s}", .{text}),
        else => std.log.debug("language server: {s}", .{text}),
    }
}

// --- Problems --- //

fn diagnostics(ctx: ?*anyopaque, doc: *const lsp.Document, list: []const types.Diagnostic) void {
    const self = of(ctx);
    const f = for (self.files.items) |f| {
        if (f.doc == doc) break f;
    } else return;
    self.showProblems(f, list) catch |err| log(err);
}

fn showProblems(self: *Server, f: *File, list: []const types.Diagnostic) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var out: std.ArrayList(features.Problem) = .empty;
    for (list) |d| {
        const text = results.message(d);
        if (self.options.keep) |keep| if (!keep(self.options.ctx, f.buffer, text)) continue;
        const span = f.doc.span(d.range, self.client.encoding);
        var p: features.Problem = .{ .from = span.from, .to = span.to, .message = text, .source = d.source orelse "", .severity = switch (d.severity orelse .Error) {
            .Warning => .warning,
            .Information => .info,
            .Hint => .hint,
            else => .@"error",
        } };
        for (d.tags orelse &.{}) |t| switch (t) {
            .Unnecessary => p.unnecessary = true,
            .Deprecated => p.deprecated = true,
            else => {},
        };
        try out.append(arena_state.allocator(), p);
    }
    try f.buffer.setProblems(out.items);
}

// --- Highlighting --- //

// A question that may be answered after the file is gone.
const Ask = struct { server: *Server, buffer: u32, version: u32 = 0, view: ?*View = null, ticket: features.Ticket = undefined, feature: Feature = .hover };

fn newAsk(a: Ask) !*Ask {
    const ask = try gpa.create(Ask);
    ask.* = a;
    return ask;
}

fn fileFor(self: *const Server, id: u32) ?*File {
    for (self.files.items) |f| if (f.buffer.id == id) return f;
    return null;
}

fn askTokens(self: *Server, f: *File) !void {
    if (!self.client.supports("textDocument/semanticTokens/full")) return;
    const ask = try newAsk(.{ .server = self, .buffer = f.buffer.id, .version = f.buffer.model.version });
    errdefer gpa.destroy(ask);
    f.asking = true;
    f.stale = false;
    errdefer f.asking = false;
    const has_delta = switch (self.client.capabilities.semanticTokensProvider orelse return error.NotReady) {
        inline else => |p| if (p.full) |full| full == .semantic_tokens_full_delta and (full.semantic_tokens_full_delta.delta orelse false) else false,
    };
    if (has_delta) if (f.result_id) |id| {
        _ = try self.client.request("textDocument/semanticTokens/full/delta", .{ .textDocument = .{ .uri = f.doc.uri }, .previousResultId = id }, ask, gotDelta);
        return;
    };
    _ = try self.client.request("textDocument/semanticTokens/full", .{ .textDocument = .{ .uri = f.doc.uri } }, ask, gotTokens);
}

fn gotTokens(ask: *Ask, reply: lsp.Client.Reply("textDocument/semanticTokens/full")) void {
    defer gpa.destroy(ask);
    const f = ask.server.fileFor(ask.buffer) orelse return;
    f.asking = false;
    const r = switch (reply) {
        .ok => |r| r orelse return,
        else => return,
    };
    const data = gpa.dupe(u32, r.data) catch return;
    ask.server.showTokens(f, ask, data, r.resultId) catch |err| log(err);
}

fn gotDelta(ask: *Ask, reply: lsp.Client.Reply("textDocument/semanticTokens/full/delta")) void {
    defer gpa.destroy(ask);
    const f = ask.server.fileFor(ask.buffer) orelse return;
    f.asking = false;
    const r = switch (reply) {
        .ok => |r| r orelse return,
        .cancelled => return,
        .failed => {
            // It doesn't know that id any more.
            f.forget();
            f.stale = true;
            return f.timer.start(f, 0);
        },
    };
    switch (r) {
        .semantic_tokens => |full| ask.server.showTokens(f, ask, gpa.dupe(u32, full.data) catch return, full.resultId) catch |err| log(err),
        .semantic_tokens_delta => |d| {
            const data = results.tokensDelta(gpa, f.data, d.edits) catch {
                f.forget();
                f.stale = true;
                return f.timer.start(f, 0);
            };
            ask.server.showTokens(f, ask, data, d.resultId) catch |err| log(err);
        },
    }
}

// Keeps `data`.
fn showTokens(self: *Server, f: *File, ask: *const Ask, data: []u32, id: ?[]const u8) !void {
    f.forget();
    f.data = data;
    if (id) |i| f.result_id = try gpa.dupe(u8, i);
    if (ask.version != f.buffer.model.version) {
        // Typed on meanwhile, so these are in the wrong places.
        f.stale = true;
        if (!f.timer.running()) f.timer.start(f, quiet_ms);
        return;
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const legend = results.legend(self.client.capabilities) orelse return;
    const kinds = try arena.alloc(core.tokens.Kind, legend.tokenTypes.len);
    for (kinds, legend.tokenTypes) |*k, name| k.* = kindOf(name);
    const list = try results.semanticTokens(arena, f.doc, data, self.client.encoding);
    var out: std.ArrayList(core.tokens.Token) = try .initCapacity(arena, list.len);
    var last: u32 = 0;
    for (list) |t| {
        if (t.type >= kinds.len or t.from < last) continue;
        var modifiers: core.tokens.Modifiers = .{};
        for (legend.tokenModifiers, 0..) |name, bit| {
            if (bit >= 32 or (t.modifiers >> @intCast(bit)) & 1 == 0) continue;
            if (std.mem.eql(u8, name, "deprecated")) modifiers.deprecated = true;
            if (std.mem.eql(u8, name, "readonly")) modifiers.readonly = true;
        }
        out.appendAssumeCapacity(.{ .from = t.from, .to = t.to, .kind = kinds[t.type], .modifiers = modifiers });
        last = t.to;
    }
    try f.buffer.setSemantic(out.items);
}

fn kindOf(name: []const u8) core.tokens.Kind {
    const map = std.StaticStringMap(core.tokens.Kind).initComptime(.{
        .{ "namespace", .module },
        .{ "type", .type },
        .{ "class", .type },
        .{ "enum", .type },
        .{ "interface", .type },
        .{ "struct", .type },
        .{ "union", .type },
        .{ "opaque", .type },
        .{ "typeParameter", .type },
        .{ "parameter", .parameter },
        .{ "variable", .variable },
        .{ "property", .property },
        .{ "enumMember", .property },
        .{ "errorTag", .property },
        .{ "event", .property },
        .{ "function", .function },
        .{ "method", .function },
        .{ "macro", .function },
        .{ "builtin", .builtin },
        .{ "keyword", .keyword },
        .{ "keywordLiteral", .boolean },
        .{ "modifier", .keyword },
        .{ "comment", .comment },
        .{ "string", .string },
        .{ "escapeSequence", .escape },
        .{ "regexp", .string },
        .{ "number", .number },
        .{ "operator", .operator },
        .{ "decorator", .attribute },
        .{ "attribute", .attribute },
        .{ "tag", .tag },
        .{ "label", .label },
    });
    return map.get(name) orelse .none;
}

// --- Answering views --- //

fn supports(ctx: *anyopaque, buffer: *const Buffer, feature: Feature) bool {
    const self = of(ctx);
    if (self.client.state != .ready or self.fileOf(buffer) == null) return false;
    const c = &self.client;
    return switch (feature) {
        .completion => c.supports("textDocument/completion"),
        .hover => c.supports("textDocument/hover"),
        .signature => c.supports("textDocument/signatureHelp"),
        .definition => c.supports("textDocument/definition"),
        .type_definition => c.supports("textDocument/typeDefinition"),
        .implementation => c.supports("textDocument/implementation"),
        .references => c.supports("textDocument/references"),
        .symbols => c.supports("textDocument/documentSymbol"),
        .rename => c.supports("textDocument/rename"),
        .actions => c.supports("textDocument/codeAction"),
        .format => c.supports("textDocument/formatting"),
        .format_range => c.supports("textDocument/rangeFormatting"),
    };
}

fn triggers(ctx: *anyopaque, _: *const Buffer, feature: Feature) []const []const u8 {
    const c = &of(ctx).client.capabilities;
    return switch (feature) {
        .completion => if (c.completionProvider) |p| p.triggerCharacters orelse &.{} else &.{},
        .signature => if (c.signatureHelpProvider) |p| p.triggerCharacters orelse &.{} else &.{},
        else => &.{},
    };
}

const Asked = struct { ask: *Ask, file: *File, at: struct { textDocument: types.TextDocument.Identifier, position: types.Position } };

fn asked(self: *Server, view: *View, t: features.Ticket, pos: u32) !Asked {
    const f = self.fileFor(t.buffer) orelse return error.NotReady;
    return .{
        .ask = try newAsk(.{ .server = self, .buffer = t.buffer, .version = t.version, .view = view, .ticket = t }),
        .file = f,
        .at = .{ .textDocument = .{ .uri = f.doc.uri }, .position = f.doc.position(pos, self.client.encoding) },
    };
}

// Gives up the question if it couldn't be sent.
fn sent(ask: *Ask, result: anyerror!i64) void {
    _ = result catch |err| {
        gpa.destroy(ask);
        log(err);
    };
}

fn viewOf(ask: *const Ask) ?*View {
    return if (View.isAlive(ask.view.?)) ask.view else null;
}

fn complete(ctx: *anyopaque, view: *View, t: features.Ticket, pos: u32, trigger: ?[]const u8) void {
    const self = of(ctx);
    const q = self.asked(view, t, pos) catch |err| return log(err);
    sent(q.ask, self.client.request("textDocument/completion", .{
        .textDocument = q.at.textDocument,
        .position = q.at.position,
        .context = .{ .triggerKind = if (trigger != null) .TriggerCharacter else .Invoked, .triggerCharacter = trigger },
    }, q.ask, gotCompletion));
}

fn gotCompletion(ask: *Ask, reply: lsp.Client.Reply("textDocument/completion")) void {
    defer gpa.destroy(ask);
    const view = viewOf(ask) orelse return;
    const result = if (reply == .ok) reply.ok else null;
    const r = result orelse return view.completion.give(ask.ticket, &.{}, false);
    ask.server.giveItems(ask, view, switch (r) {
        .completion_items => |list| list,
        .completion_list => |l| l.items,
    }, r == .completion_list and r.completion_list.isIncomplete) catch |err| log(err);
}

fn giveItems(self: *Server, ask: *const Ask, view: *View, list: []const types.completion.Item, incomplete: bool) !void {
    const f = self.fileFor(ask.buffer) orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // More about them is asked for with all the server said of them.
    const resolves = self.client.supports("completionItem/resolve");
    clear(&self.items);
    // The places are of the text that was asked about, whose lines may have grown by now.
    const now = f.buffer.model.version == ask.version;
    const all_commits = if (self.client.capabilities.completionProvider) |p| p.allCommitCharacters orelse &.{} else &.{};
    const out = try arena.alloc(features.Item, list.len);
    for (list, out, 0..) |i, *o, n| {
        if (resolves) try self.items.append(gpa, try stringify(i));
        const range: ?types.Range = if (i.textEdit) |e| switch (e) {
            .text_edit => |x| x.range,
            .insert_replace_edit => |x| x.insert,
        } else null;
        o.* = .{
            .label = i.label,
            .suffix = if (i.labelDetails) |d| d.detail orelse "" else "",
            .detail = i.detail orelse if (i.labelDetails) |d| d.description orelse "" else "",
            .documentation = if (i.documentation) |d| try results.documentation(arena, d) else "",
            .kind = itemKind(i.kind),
            .sort = i.sortText orelse "",
            .filter = i.filterText orelse "",
            .insert = if (i.textEdit) |e| switch (e) {
                inline else => |x| x.newText,
            } else i.insertText orelse i.label,
            .snippet = i.insertTextFormat == .Snippet,
            // On the cursor's own line only what is before it counts, and that is as it was.
            .replace = if (range) |r| blk: {
                const s = f.doc.span(r, self.client.encoding);
                break :blk .{ .from = s.from, .to = s.to };
            } else null,
            .also = if (now) (toChanges(arena, f, i.additionalTextEdits orelse &.{}) catch &.{}) else &.{},
            .commit = i.commitCharacters orelse all_commits,
            .preselect = i.preselect orelse false,
            .deprecated = isDeprecated(i),
            .data = n,
        };
    }
    view.completion.give(ask.ticket, out, incomplete);
}

fn isDeprecated(i: types.completion.Item) bool {
    for (i.tags orelse &.{}) |t| if (t == .Deprecated) return true;
    return i.deprecated orelse false;
}

fn itemKind(k: ?types.completion.Item.Kind) features.Kind {
    // In the same order.
    const n = @backingInt(k orelse return .text);
    return if (n >= 1 and n <= 25) @fromBackingInt(@as(@typeInfo(features.Kind).@"enum".tag_type, @intCast(n - 1))) else .text;
}

fn stringify(value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(gpa, value, .{ .emit_null_optional_fields = false });
}

fn clear(list: *std.ArrayList([]const u8)) void {
    for (list.items) |s| gpa.free(s);
    list.clearRetainingCapacity();
}

fn resolve(ctx: *anyopaque, view: *View, t: features.Ticket, data: usize) void {
    const self = of(ctx);
    if (data >= self.items.items.len) return;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const item = std.json.parseFromSliceLeaky(types.completion.Item, arena_state.allocator(), self.items.items[data], .{ .ignore_unknown_fields = true }) catch return;
    // The item is told by its place in the list.
    const ask = newAsk(.{ .server = self, .buffer = t.buffer, .version = @intCast(data), .view = view, .ticket = t }) catch return;
    sent(ask, self.client.request("completionItem/resolve", item, ask, gotItem));
}

fn gotItem(ask: *Ask, reply: lsp.Client.Reply("completionItem/resolve")) void {
    defer gpa.destroy(ask);
    const view = viewOf(ask) orelse return;
    if (reply != .ok) return;
    const f = ask.server.fileFor(ask.buffer) orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const documentation = if (reply.ok.documentation) |d| results.documentation(arena, d) catch return else "";
    const also: []const Change = if (view.isCurrent(ask.ticket)) toChanges(arena, f, reply.ok.additionalTextEdits orelse &.{}) catch &.{} else &.{};
    view.completion.describe(ask.ticket, ask.version, reply.ok.detail orelse "", documentation, also);
}

fn hover(ctx: *anyopaque, view: *View, t: features.Ticket, pos: u32) void {
    const self = of(ctx);
    const q = self.asked(view, t, pos) catch |err| return log(err);
    sent(q.ask, self.client.request("textDocument/hover", .{ .textDocument = q.at.textDocument, .position = q.at.position }, q.ask, gotHover));
}

fn gotHover(ask: *Ask, reply: lsp.Client.Reply("textDocument/hover")) void {
    defer gpa.destroy(ask);
    const view = viewOf(ask) orelse return;
    const h = (if (reply == .ok) reply.ok else null) orelse return;
    const f = ask.server.fileFor(ask.buffer) orelse return;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const text = results.hover(arena.allocator(), h) catch return;
    const span: ?features.Span = if (h.range) |r| blk: {
        const s = f.doc.span(r, ask.server.client.encoding);
        break :blk .{ .from = s.from, .to = s.to };
    } else null;
    view.tip.giveHover(ask.ticket, text, span);
}

fn signature(ctx: *anyopaque, view: *View, t: features.Ticket, pos: u32, trigger: ?[]const u8) void {
    const self = of(ctx);
    const q = self.asked(view, t, pos) catch |err| return log(err);
    sent(q.ask, self.client.request("textDocument/signatureHelp", .{
        .textDocument = q.at.textDocument,
        .position = q.at.position,
        .context = .{ .triggerKind = if (trigger != null) .TriggerCharacter else .Invoked, .triggerCharacter = trigger, .isRetrigger = view.tip.signature != null },
    }, q.ask, gotSignature));
}

fn gotSignature(ask: *Ask, reply: lsp.Client.Reply("textDocument/signatureHelp")) void {
    defer gpa.destroy(ask);
    const view = viewOf(ask) orelse return;
    const help = (if (reply == .ok) reply.ok else null) orelse return view.tip.giveSignature(ask.ticket, null);
    if (help.signatures.len == 0) return view.tip.giveSignature(ask.ticket, null);
    const s = help.signatures[@min(help.activeSignature orelse 0, help.signatures.len - 1)];
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: features.Signature = .{ .label = s.label, .documentation = if (s.documentation) |d| results.documentation(arena.allocator(), d) catch "" else "" };
    if (s.activeParameter orelse help.activeParameter) |n| if (s.parameters) |list| if (n < list.len) {
        out.active = switch (list[n].label) {
            .string => |text| if (std.mem.find(u8, s.label, text)) |at| .{ .from = @intCast(at), .to = @intCast(at + text.len) } else null,
            // These are always in UTF-16.
            .tuple_1 => |r| .{ .from = @intCast(core.unicode.fromUtf16(s.label, r[0])), .to = @intCast(core.unicode.fromUtf16(s.label, r[1])) },
        };
        if (list[n].documentation) |d| if (out.documentation.len == 0) {
            out.documentation = results.documentation(arena.allocator(), d) catch "";
        };
    };
    view.tip.giveSignature(ask.ticket, out);
}

fn find(ctx: *anyopaque, view: *View, t: features.Ticket, feature: Feature, pos: u32) void {
    const self = of(ctx);
    const q = self.asked(view, t, pos) catch |err| return log(err);
    q.ask.feature = feature;
    const c = &self.client;
    switch (feature) {
        .references => sent(q.ask, c.request("textDocument/references", .{ .textDocument = q.at.textDocument, .position = q.at.position, .context = .{ .includeDeclaration = true } }, q.ask, Places("textDocument/references").got)),
        .type_definition => sent(q.ask, c.request("textDocument/typeDefinition", .{ .textDocument = q.at.textDocument, .position = q.at.position }, q.ask, Places("textDocument/typeDefinition").got)),
        .implementation => sent(q.ask, c.request("textDocument/implementation", .{ .textDocument = q.at.textDocument, .position = q.at.position }, q.ask, Places("textDocument/implementation").got)),
        else => sent(q.ask, c.request("textDocument/definition", .{ .textDocument = q.at.textDocument, .position = q.at.position }, q.ask, Places("textDocument/definition").got)),
    }
}

fn Places(comptime method: []const u8) type {
    return struct {
        fn got(ask: *Ask, reply: lsp.Client.Reply(method)) void {
            defer gpa.destroy(ask);
            const view = viewOf(ask) orelse return;
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const list = if (reply == .ok) results.targets(arena, reply.ok) catch return else &.{};
            const out = arena.alloc(features.Place, list.len) catch return;
            for (out, list) |*o, p| o.* = ask.server.placeOf(p);
            view.givePlaces(ask.ticket, ask.feature, out);
        }
    };
}

fn placeOf(self: *const Server, p: results.Target) features.Place {
    // As the view knows its own file, however the server spells it.
    const uri = if (self.client.document(p.uri)) |d| d.uri else p.uri;
    return .{ .uri = uri, .line = p.range.start.line, .character = p.range.start.character, .unit = switch (self.client.encoding) {
        .@"utf-8" => .utf8,
        .@"utf-16" => .utf16,
        .@"utf-32" => .utf32,
    } };
}

fn symbols(ctx: *anyopaque, view: *View, t: features.Ticket) void {
    const self = of(ctx);
    const q = self.asked(view, t, 0) catch |err| return log(err);
    sent(q.ask, self.client.request("textDocument/documentSymbol", .{ .textDocument = q.at.textDocument }, q.ask, gotSymbols));
}

fn gotSymbols(ask: *Ask, reply: lsp.Client.Reply("textDocument/documentSymbol")) void {
    defer gpa.destroy(ask);
    const view = viewOf(ask) orelse return;
    const f = ask.server.fileFor(ask.buffer) orelse return;
    const r = (if (reply == .ok) reply.ok else null) orelse return view.prompt.giveSymbols(ask.ticket, &.{});
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list = results.symbols(arena, r) catch return;
    const out = arena.alloc(features.Symbol, list.len) catch return;
    for (out, list) |*o, s| {
        const span = f.doc.span(s.selection, ask.server.client.encoding);
        o.* = .{ .name = s.name, .detail = s.detail, .kind = symbolKind(s.kind), .at = .{ .from = span.from, .to = span.to }, .depth = s.depth };
    }
    view.prompt.giveSymbols(ask.ticket, out);
}

fn symbolKind(k: types.SymbolKind) features.Kind {
    return switch (k) {
        .File => .file,
        .Module, .Namespace, .Package => .module,
        .Class, .Object => .class,
        .Method => .method,
        .Property, .Key => .property,
        .Field => .field,
        .Constructor => .constructor,
        .Enum => .@"enum",
        .Interface => .interface,
        .Function => .function,
        .Constant => .constant,
        .EnumMember => .enum_member,
        .Struct => .@"struct",
        .Event => .event,
        .Operator => .operator,
        .TypeParameter => .type_parameter,
        .String, .Number, .Boolean, .Array, .Null => .value,
        else => .variable,
    };
}

fn format(ctx: *anyopaque, view: *View, t: features.Ticket, span: ?features.Span) void {
    const self = of(ctx);
    const q = self.asked(view, t, 0) catch |err| return log(err);
    const o = q.file.buffer.model.options;
    const options: types.FormattingOptions = .{ .tabSize = o.tab_size, .insertSpaces = o.insert_spaces };
    if (span) |s| {
        sent(q.ask, self.client.request("textDocument/rangeFormatting", .{ .textDocument = q.at.textDocument, .range = q.file.doc.range(.{ .from = s.from, .to = s.to }, self.client.encoding), .options = options }, q.ask, Formatted("textDocument/rangeFormatting").got));
    } else {
        sent(q.ask, self.client.request("textDocument/formatting", .{ .textDocument = q.at.textDocument, .options = options }, q.ask, Formatted("textDocument/formatting").got));
    }
}

fn Formatted(comptime method: []const u8) type {
    return struct {
        fn got(ask: *Ask, reply: lsp.Client.Reply(method)) void {
            defer gpa.destroy(ask);
            const view = viewOf(ask) orelse return;
            const f = ask.server.fileFor(ask.buffer) orelse return;
            const list = switch (reply) {
                .ok => |r| r orelse return,
                .failed => |e| return view.say(e.message),
                .cancelled => return,
            };
            // Before the edits are placed, as they are in the text that was asked about.
            if (!view.isCurrent(ask.ticket)) return;
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            view.giveFormat(ask.ticket, toChanges(arena.allocator(), f, list) catch |err| return log(err));
        }
    };
}

fn toChanges(arena: Allocator, f: *const File, list: []const types.TextEdit) ![]Change {
    const edits = try results.edits(arena, f.doc, list, f.server.client.encoding);
    const out = try arena.alloc(Change, edits.len);
    for (out, edits) |*c, e| c.* = .{ .from = e.from, .to = e.to, .insert = try core.Text.normalize(arena, e.insert) };
    return out;
}

// --- Edits of several files --- //

fn rename(ctx: *anyopaque, view: *View, t: features.Ticket, pos: u32, name: []const u8) void {
    const self = of(ctx);
    const q = self.asked(view, t, pos) catch |err| return log(err);
    sent(q.ask, self.client.request("textDocument/rename", .{ .textDocument = q.at.textDocument, .position = q.at.position, .newName = name }, q.ask, gotRename));
}

fn gotRename(ask: *Ask, reply: lsp.Client.Reply("textDocument/rename")) void {
    defer gpa.destroy(ask);
    const view = viewOf(ask) orelse return;
    switch (reply) {
        .ok => |r| {
            const e = r orelse return view.say("Nothing to rename here");
            if (!view.isCurrent(ask.ticket)) return;
            if (!ask.server.make(e)) view.say("Some files couldn't be changed");
        },
        .failed => |f| view.say(f.message),
        .cancelled => {},
    }
}

fn applyEdit(ctx: ?*anyopaque, _: *lsp.Client, e: types.WorkspaceEdit) bool {
    return of(ctx).make(e);
}

// Whether all of it could be made. Files that can't be changed stop it before anything is.
fn make(self: *Server, e: types.WorkspaceEdit) bool {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list = results.fileEdits(arena, e) catch return false;
    const Planned = struct { buffer: *Buffer, changes: []const Change };
    var plan: std.ArrayList(Planned) = .empty;
    for (list) |x| {
        if (x != .edit) return false;
        const uri = x.edit.uri;
        const f = self.fileForUri(uri) orelse blk: {
            const load = self.options.load orelse return false;
            const b = load(self.options.ctx, self, uri) orelse return false;
            break :blk self.fileOf(b) orelse return false;
        };
        if (f.buffer.model.options.read_only) return false;
        if (x.edit.version) |v| if (v != f.doc.version) return false;
        const changes = toChanges(arena, f, x.edit.edits) catch return false;
        plan.append(arena, .{ .buffer = f.buffer, .changes = changes }) catch return false;
    }
    for (plan.items) |p| {
        p.buffer.model.edit(p.changes, .{}) catch return false;
        if (p.buffer.view) |v| v.follow();
    }
    return true;
}

fn fileForUri(self: *const Server, uri: []const u8) ?*File {
    const doc = self.client.document(uri) orelse return null;
    for (self.files.items) |f| if (f.doc == doc) return f;
    return null;
}

fn askActions(ctx: *anyopaque, view: *View, t: features.Ticket, from: u32, to: u32) void {
    const self = of(ctx);
    const q = self.asked(view, t, from) catch |err| return log(err);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    // The problems there, which fixes are for.
    var about: std.ArrayList(types.Diagnostic) = .empty;
    for (q.file.buffer.problems.items) |p| {
        if (p.to < from or p.from > to) continue;
        about.append(arena_state.allocator(), .{
            .range = q.file.doc.range(.{ .from = p.from, .to = p.to }, self.client.encoding),
            .message = .{ .string = p.message },
            .source = if (p.source.len > 0) p.source else null,
            .severity = switch (p.severity) {
                .@"error" => .Error,
                .warning => .Warning,
                .info => .Information,
                .hint => .Hint,
            },
        }) catch return;
    }
    sent(q.ask, self.client.request("textDocument/codeAction", .{
        .textDocument = q.at.textDocument,
        .range = q.file.doc.range(.{ .from = from, .to = to }, self.client.encoding),
        .context = .{ .diagnostics = about.items, .triggerKind = .Invoked },
    }, q.ask, gotActions));
}

fn gotActions(ask: *Ask, reply: lsp.Client.Reply("textDocument/codeAction")) void {
    defer gpa.destroy(ask);
    const view = viewOf(ask) orelse return;
    const self = ask.server;
    clear(&self.actions);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var titles: std.ArrayList([]const u8) = .empty;
    if (reply == .ok) if (reply.ok) |list| for (list) |a| {
        if (a == .code_action and a.code_action.disabled != null) continue;
        const text = stringify(a) catch return;
        self.actions.append(gpa, text) catch return gpa.free(text);
        titles.append(arena.allocator(), switch (a) {
            inline else => |x| x.title,
        }) catch return;
    };
    self.actions_for = ask.version;
    view.prompt.giveActions(ask.ticket, titles.items);
}

fn act(ctx: *anyopaque, view: *View, index: usize) void {
    const self = of(ctx);
    const b = view.buffer orelse return;
    if (index >= self.actions.items.len or b.model.version != self.actions_for) return;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const action = std.json.parseFromSliceLeaky(types.CodeAction.Result, arena.allocator(), self.actions.items[index], .{ .ignore_unknown_fields = true }) catch |err| return log(err);
    switch (action) {
        .command => |c| self.runCommand(c),
        .code_action => |a| {
            if (a.edit == null and a.command == null) {
                const ask = newAsk(.{ .server = self, .buffer = b.id, .version = b.model.version, .view = view }) catch return;
                return sent(ask, self.client.request("codeAction/resolve", a, ask, gotAction));
            }
            self.doAction(view, a);
        },
    }
}

fn gotAction(ask: *Ask, reply: lsp.Client.Reply("codeAction/resolve")) void {
    defer gpa.destroy(ask);
    const view = viewOf(ask) orelse return;
    const b = view.buffer orelse return;
    if (reply == .ok and b.id == ask.buffer and b.model.version == ask.version) ask.server.doAction(view, reply.ok);
}

fn doAction(self: *Server, view: *View, a: types.CodeAction) void {
    if (a.edit) |e| if (!self.make(e)) return view.say("Some files couldn't be changed");
    if (a.command) |c| self.runCommand(c);
}

fn runCommand(self: *Server, c: types.Command) void {
    const ask = newAsk(.{ .server = self, .buffer = 0 }) catch return;
    sent(ask, self.client.request("workspace/executeCommand", .{ .command = c.command, .arguments = c.arguments }, ask, struct {
        fn done(k: *Ask, reply: lsp.Client.Reply("workspace/executeCommand")) void {
            if (reply == .failed) std.log.warn("language server: {s}", .{reply.failed.message});
            gpa.destroy(k);
        }
    }.done));
}
