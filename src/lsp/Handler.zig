const Handler = @This();

const std = @import("std");
const builtin = @import("builtin");
const lsp = @import("lsp");
const lang = @import("lang");
const zx_info = @import("zx_info");
const html_hover = @import("features/hover.zig");
const html_complete = @import("features/autocomplete.zig");
const props = @import("features/props.zig");
const shadow = @import("features/shadow.zig");
const text = @import("text.zig");
const markup_tokens = @import("features/markup_tokens.zig");
const mdzx = @import("mdzx.zig");
pub const Zls = @import("Handler/Zls.zig");
pub const Checker = @import("Handler/Checker.zig");

const Mapped = lang.Markdown.Mapped;
const Range = lsp.types.flat.Range;
const Position = lsp.types.flat.Position;

const Document = struct {
    source: [:0]const u8,
    // `.mdzx` only: the ZX that `source` becomes, and where each part of it is from.
    mapped: ?Mapped,
    // Of `mapped` if there is one, else of `source`.
    tree: lang.Parse,

    fn init(allocator: std.mem.Allocator, uri: []const u8, text_source: []const u8) !Document {
        const source = try allocator.dupeSentinel(u8, text_source, 0);
        errdefer allocator.free(source);
        var mapped: ?Mapped = if (mdzx.isMdzxUri(uri))
            lang.Markdown.transpileMapped(allocator, source, .{}) catch |err| switch (err) {
                error.UserDeclaredRender => mdzx.declares_render,
                else => |e| return e,
            }
        else
            null;
        errdefer if (mapped) |*m| m.deinit(allocator);
        return .{
            .source = source,
            .mapped = mapped,
            .tree = try .parse(allocator, if (mapped) |m| m.source else source, .zx),
        };
    }

    fn deinit(doc: *Document, allocator: std.mem.Allocator) void {
        doc.tree.deinit(allocator);
        if (doc.mapped) |*m| m.deinit(allocator);
        allocator.free(doc.source);
    }

    fn asMdzx(doc: *const Document, encoding: lsp.offsets.Encoding) ?mdzx.Doc {
        return .{ .source = doc.source, .mapped = doc.mapped orelse return null, .encoding = encoding };
    }

    // Offset in `tree`; null in the prose of an `.mdzx` file.
    fn offsetAt(doc: *const Document, position: Position, encoding: lsp.offsets.Encoding) ?u32 {
        const offset = text.positionToOffset(doc.source, position, encoding);
        return @intCast(if (doc.mapped) |m| m.toOut(offset) orelse return null else offset);
    }

    // Whether ZLS sees what is at `offset` of `tree`: code, or the name of a component.
    fn isZig(doc: *const Document, offset: u32) bool {
        if (doc.tree.codeAt(offset) != null) return true;
        const element = doc.tree.elementAt(offset) orelse return false;
        if (!lang.Ast.check.elements.isComponent(doc.tree.text(element.name))) return false;
        return element.name.touches(offset) or if (element.close) |close| close.name.touches(offset) else false;
    }

    // Editor range of a span of `tree`.
    fn rangeOf(doc: *const Document, span: lang.Parse.Span, encoding: lsp.offsets.Encoding) ?Range {
        if (doc.asMdzx(encoding)) |m| return m.sourceRangeOfView(span.start, span.end);
        return .{
            .start = text.offsetToPosition(doc.source, span.start, encoding),
            .end = text.offsetToPosition(doc.source, span.end, encoding),
        };
    }
};

// Type-erased backing language server (typically ZLS).
// ZX-specific features live on `Handler`; Zig IDE features go through this vtable.
pub const VTable = struct {
    destroy: *const fn (ptr: *anyopaque) void,

    // Handle an LSP request. Write the result into `result` (typed as `lsp.ResultType(method)`).
    // Noop implementations leave `result` untouched (caller pre-fills a null/empty default).
    request: *const fn (
        ptr: *anyopaque,
        arena: std.mem.Allocator,
        method: []const u8,
        params: *const anyopaque,
        result: *anyopaque,
    ) anyerror!void,

    // Handle an LSP notification.
    notification: *const fn (
        ptr: *anyopaque,
        arena: std.mem.Allocator,
        method: []const u8,
        params: *const anyopaque,
    ) anyerror!void,

    // Forward a JSON-RPC response from the client (e.g. workspace/configuration).
    onResponse: *const fn (
        ptr: *anyopaque,
        arena: std.mem.Allocator,
        response: lsp.JsonRPCMessage.Response,
    ) void,

    // The root file of the module that `@import(name)` finds.
    modulePath: *const fn (ptr: *anyopaque, name: []const u8) ?[]const u8,

    // The text of a document that is open in the editor.
    openSource: *const fn (ptr: *anyopaque, arena: std.mem.Allocator, uri: []const u8) ?[]const u8,
};

fn destroyNoop(_: *anyopaque) void {}

fn requestNoop(
    _: *anyopaque,
    _: std.mem.Allocator,
    _: []const u8,
    _: *const anyopaque,
    _: *anyopaque,
) anyerror!void {}

fn notificationNoop(
    _: *anyopaque,
    _: std.mem.Allocator,
    _: []const u8,
    _: *const anyopaque,
) anyerror!void {}

fn onResponseNoop(
    _: *anyopaque,
    _: std.mem.Allocator,
    _: lsp.JsonRPCMessage.Response,
) void {}

fn modulePathNoop(_: *anyopaque, _: []const u8) ?[]const u8 {
    return null;
}

fn openSourceNoop(_: *anyopaque, _: std.mem.Allocator, _: []const u8) ?[]const u8 {
    return null;
}

pub const noop_vtable: VTable = .{
    .destroy = destroyNoop,
    .request = requestNoop,
    .notification = notificationNoop,
    .onResponse = onResponseNoop,
    .modulePath = modulePathNoop,
    .openSource = openSourceNoop,
};

// Sentinel backing used when no Zig language server is attached.
pub const noop_ptr: *anyopaque = @ptrFromInt(std.math.maxInt(usize));

allocator: std.mem.Allocator,
transport: *lsp.Transport,
io: std.Io,
offset_encoding: lsp.offsets.Encoding,
documents: std.StringHashMapUnmanaged(Document),
// The version ZLS has of each shadow, by the URI of its original.
shadows: std.StringHashMapUnmanaged(i32) = .empty,
checker: Checker,
ptr: *anyopaque,
vtable: *const VTable,

pub fn init(
    allocator: std.mem.Allocator,
    transport: *lsp.Transport,
    io: std.Io,
) Handler {
    return .{
        .allocator = allocator,
        .transport = transport,
        .io = io,
        .offset_encoding = .@"utf-16",
        .documents = .empty,
        .checker = .init(allocator, io, transport),
        .ptr = noop_ptr,
        .vtable = &noop_vtable,
    };
}

// Attach a backing LSP (e.g. ZLS). Replaces any previous backing.
pub fn setBacking(handler: *Handler, ptr: *anyopaque, vtable: *const VTable) void {
    if (handler.ptr != noop_ptr) {
        handler.vtable.destroy(handler.ptr);
    }
    handler.ptr = ptr;
    handler.vtable = vtable;
}

pub fn deinit(handler: *Handler) void {
    handler.checker.deinit();
    var it = handler.documents.iterator();
    while (it.next()) |entry| {
        handler.allocator.free(entry.key_ptr.*);
        entry.value_ptr.deinit(handler.allocator);
    }
    handler.documents.deinit(handler.allocator);
    var shadows = handler.shadows.keyIterator();
    while (shadows.next()) |uri| handler.allocator.free(uri.*);
    handler.shadows.deinit(handler.allocator);
    if (handler.ptr != noop_ptr) {
        handler.vtable.destroy(handler.ptr);
    }
    handler.* = undefined;
}

fn emptyResult(comptime T: type) T {
    if (T == void) return {};
    return switch (@typeInfo(T)) {
        .optional => null,
        .void => {},
        else => @compileError("Handler.emptyResult: unsupported result type " ++ @typeName(T)),
    };
}

fn request(
    handler: *Handler,
    arena: std.mem.Allocator,
    comptime method: []const u8,
    params: lsp.ParamsType(method),
) lsp.ResultType(method) {
    const Result = lsp.ResultType(method);
    var result: Result = emptyResult(Result);
    handler.vtable.request(handler.ptr, arena, method, @ptrCast(&params), @ptrCast(&result)) catch return emptyResult(Result);
    shadow.toOriginal(arena, &result) catch return emptyResult(Result);
    return result;
}

fn notify(
    handler: *Handler,
    arena: std.mem.Allocator,
    comptime method: []const u8,
    params: lsp.ParamsType(method),
) void {
    handler.vtable.notification(handler.ptr, arena, method, @ptrCast(&params)) catch {};
}

fn isZxUri(uri: []const u8) bool {
    return std.mem.endsWith(u8, uri, ".zx") or mdzx.isMdzxUri(uri);
}

fn uriToPath(uri: []const u8) ?[]const u8 {
    return std.mem.cutPrefix(u8, uri, "file://");
}

// Stores and diagnoses the document, opens the `.zx` files it imports in ZLS, and returns
// what ZLS should see of it.
fn update(handler: *Handler, arena: std.mem.Allocator, uri: []const u8, source: []const u8) lang.Markdown.Error![]const u8 {
    var doc: Document = try .init(handler.allocator, uri, source);
    errdefer doc.deinit(handler.allocator);
    const view = try text.zlsView(arena, &doc.tree);

    if (handler.documents.getPtr(uri)) |old| {
        old.deinit(handler.allocator);
        old.* = doc;
    } else {
        const key = try handler.allocator.dupe(u8, uri);
        errdefer handler.allocator.free(key);
        try handler.documents.put(handler.allocator, key, doc);
    }

    handler.diagnose(uri, &doc) catch |err| std.log.warn("could not diagnose {s}: {t}", .{ uri, err });
    handler.openImports(arena, uri, doc.tree.source);
    return view;
}

fn openImports(handler: *Handler, arena: std.mem.Allocator, uri: []const u8, source: []const u8) void {
    const path = uriToPath(uri) orelse return;
    const dir = std.Io.Dir.path.dirname(path) orelse return;

    var rest = source;
    while (std.mem.cut(u8, rest, "@import(\"")) |import| {
        const name, rest = std.mem.cut(u8, import[1], "\")") orelse return;
        if (isZxUri(name)) handler.openImport(arena, dir, name);
        if (shadow.Kind.of(name) != null) {
            const original = importUri(handler, arena, dir, name) orelse continue;
            handler.updateShadow(arena, original) catch |err| std.log.warn("could not read {s}: {t}", .{ original, err });
        }
    }
}

// Gives ZLS the shadow of the original at `uri`.
fn updateShadow(handler: *Handler, arena: std.mem.Allocator, uri: []const u8) !void {
    const source = handler.vtable.openSource(handler.ptr, arena, uri) orelse
        try std.Io.Dir.cwd().readFileAlloc(handler.io, uriToPath(uri).?, arena, .limited(4 << 20));
    const kind = shadow.Kind.of(uri).?;
    const fields = try kind.shadow(arena, source);
    const fields_uri = try kind.shadowPath(arena, uri);

    if (handler.shadows.getPtr(uri)) |version| {
        version.* += 1;
        return handler.notify(arena, "textDocument/didChange", .{
            .textDocument = .{ .uri = fields_uri, .version = version.* },
            .contentChanges = &.{.{ .text_document_content_change_whole_document = .{ .text = fields } }},
        });
    }
    const key = try handler.allocator.dupe(u8, uri);
    errdefer handler.allocator.free(key);
    try handler.shadows.put(handler.allocator, key, 0);
    handler.notify(arena, "textDocument/didOpen", .{ .textDocument = .{
        .uri = fields_uri,
        .languageId = .{ .custom_value = "zig" },
        .version = 0,
        .text = fields,
    } });
}

// After ZLS has a change to the file at `uri`.
fn shadowChanged(handler: *Handler, arena: std.mem.Allocator, uri: []const u8) void {
    if (!handler.shadows.contains(uri)) return;
    handler.updateShadow(arena, uri) catch |err| std.log.warn("could not read {s}: {t}", .{ uri, err });
}

fn importUri(handler: *Handler, arena: std.mem.Allocator, dir: []const u8, name: []const u8) ?[]const u8 {
    const joined = std.Io.Dir.path.join(arena, &.{ dir, name }) catch return null;
    const path = switch (builtin.os.tag) {
        .wasi, .freestanding => joined,
        else => std.Io.Dir.cwd().realPathFileAlloc(handler.io, joined, arena) catch return null,
    };
    return arena.print("file://{s}", .{path}) catch null;
}

fn openImport(handler: *Handler, arena: std.mem.Allocator, dir: []const u8, name: []const u8) void {
    const uri = importUri(handler, arena, dir, name) orelse return;
    if (handler.documents.contains(uri)) return;

    const source = std.Io.Dir.cwd().readFileAlloc(handler.io, uriToPath(uri).?, arena, .limited(4 << 20)) catch return;
    handler.notify(arena, "textDocument/didOpen", .{ .textDocument = .{
        .uri = uri,
        .languageId = .{ .custom_value = "zig" },
        .version = 0,
        .text = handler.update(arena, uri, source) catch return,
    } });
}

fn diagnose(handler: *Handler, uri: []const u8, doc: *const Document) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(handler.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var out: std.ArrayList(lsp.types.flat.Diagnostic) = .empty;
    const markdown_errors = if (doc.mapped) |m| m.errors else &.{};
    for (markdown_errors) |e| {
        const line_end = std.mem.findScalarPos(u8, doc.source, e.span.start, '\n') orelse doc.source.len;
        try out.append(arena, .{
            .range = .{
                .start = text.offsetToPosition(doc.source, e.span.start, handler.offset_encoding),
                .end = text.offsetToPosition(doc.source, @min(e.span.end, line_end), handler.offset_encoding),
            },
            .severity = .Error,
            .source = "mdzx",
            .message = .{ .string = e.message },
        });
    }
    // Broken Markdown leaves broken ZX.
    if (markdown_errors.len == 0) {
        const result = try lang.Ast.transpile(arena, &doc.tree, .{ .map = .inlined });
        try handler.appendDiagnostics(arena, &out, doc, "zx", result.diagnostics.items);
        try handler.appendDiagnostics(arena, &out, doc, "zig", collectAstCheckDiagnostics(arena, &result) catch &.{});
        if (handler.propsResolver(arena, uri, doc)) |resolver| {
            var r = resolver;
            try handler.appendDiagnostics(arena, &out, doc, "zx", props.check(arena, &r, &doc.tree) catch &.{});
        }
    }
    handler.checker.publish(uri, out.items);
}

fn appendDiagnostics(
    handler: *Handler,
    arena: std.mem.Allocator,
    out: *std.ArrayList(lsp.types.flat.Diagnostic),
    doc: *const Document,
    origin: []const u8,
    diagnostics: []const lang.Ast.check.Diagnostic,
) !void {
    const encoding = handler.offset_encoding;
    const mdzx_doc = doc.asMdzx(encoding);
    for (diagnostics) |diagnostic| {
        const d = if (mdzx_doc) |*m| mdzx.sourceDiagnostic(m, diagnostic) orelse continue else diagnostic;
        try out.append(arena, .{
            .range = .{
                .start = text.byteColumnToPosition(doc.source, d.start_line, d.start_column, encoding),
                .end = text.byteColumnToPosition(doc.source, d.end_line, d.end_column, encoding),
            },
            .severity = switch (d.severity) {
                .err => .Error,
                .warning => .Warning,
            },
            .source = origin,
            .message = .{ .string = d.message },
        });
    }
}

// Run AstGen on the transpiled Zig (as `zig ast-check` / ZLS would) and map
// its errors (unused locals, redeclarations, ...) back to `.zx` positions.
// ZLS only sees raw `.zx` text it cannot parse, so it can't report these itself.
fn collectAstCheckDiagnostics(arena: std.mem.Allocator, result: *const lang.Ast.Result) ![]const lang.Ast.check.Diagnostic {
    if (result.diagnostics.hasErrors()) return &.{};
    const map = result.sourcemap orelse return &.{};

    const tree: std.zig.Ast = try .parse(arena, result.zig_source, .{ .mode = .zig });
    if (tree.errors.len != 0) return &.{};
    const zir = try std.zig.AstGen.generate(arena, tree);
    if (!zir.hasCompileErrors()) return &.{};

    var wip: std.zig.ErrorBundle.Wip = try .init(arena);
    try wip.addZirErrorMessages(zir, tree, tree.source, "");
    const bundle = try wip.toOwnedBundle("");

    var diags = std.ArrayList(lang.Ast.check.Diagnostic).empty;
    for (bundle.getMessages()) |msg_index| {
        const msg = bundle.getErrorMessage(msg_index);
        if (msg.src_loc == .none) continue;
        const loc = bundle.getSourceLocation(msg.src_loc);

        const start = map.generatedToSource(@intCast(loc.line), @intCast(loc.column)) orelse continue;
        if (start.source_line < 0 or start.source_column < 0) continue;

        const end_loc = std.zig.findLineColumn(tree.source, loc.span_end);
        var end_line: u32 = @intCast(start.source_line);
        var end_column: u32 = @intCast(start.source_column);
        if (map.generatedToSource(@intCast(end_loc.line), @intCast(end_loc.column))) |end| {
            if (end.source_line > start.source_line or
                (end.source_line == start.source_line and end.source_column > start.source_column))
            {
                end_line = @intCast(end.source_line);
                end_column = @intCast(end.source_column);
            }
        }

        try diags.append(arena, .{
            .message = bundle.nullTerminatedString(msg.msg),
            .start_line = @intCast(start.source_line),
            .start_column = @intCast(start.source_column),
            .end_line = end_line,
            .end_column = end_column,
            .severity = .err,
        });
    }
    return diags.items;
}

// Resolves component props for `doc`, reading its imports.
fn propsResolver(handler: *Handler, arena: std.mem.Allocator, uri: []const u8, doc: *const Document) ?props.Resolver {
    return props.Resolver.init(arena, uriToPath(uri) orelse "", &doc.tree, .{ .ctx = handler, .readFn = readImport, .modulePathFn = modulePath }) catch null;
}

fn modulePath(ctx: *anyopaque, name: []const u8) ?[]const u8 {
    const handler: *Handler = @ptrCast(@alignCast(ctx));
    return handler.vtable.modulePath(handler.ptr, name);
}

fn readImport(ctx: *anyopaque, arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const handler: *Handler = @ptrCast(@alignCast(ctx));
    const uri = arena.print("file://{s}", .{path}) catch return null;
    if (handler.documents.get(uri)) |doc| return doc.source;
    return std.Io.Dir.cwd().readFileAlloc(handler.io, path, arena, .limited(4 << 20)) catch null;
}

// How a result's ranges get back to an `.mdzx` file: all of them, only those with its URI,
// or like those, with a lookup that ends at a generated `const name = self.name;` going on
// to the field.
const Mapping = enum { ranges, locations, lookup };

// A request about one position. ZLS has nothing to say about markup.
fn requestAt(
    handler: *Handler,
    arena: std.mem.Allocator,
    comptime method: []const u8,
    params: lsp.ParamsType(method),
    comptime mapping: Mapping,
) lsp.ResultType(method) {
    const uri = params.textDocument.uri;
    const doc = handler.documents.getPtr(uri) orelse return handler.request(arena, method, params);
    const offset = doc.offsetAt(params.position, handler.offset_encoding) orelse return null;
    if (!doc.isZig(offset)) return null;
    const view = doc.asMdzx(handler.offset_encoding) orelse return handler.request(arena, method, params);

    var p = params;
    p.position = view.toViewPosition(params.position) orelse return null;
    var result = handler.request(arena, method, p);
    if (mapping == .lookup) {
        if (result == null) {
            if (mdzx.fieldAccessAt(&view, p.position)) |field| {
                p.position = field;
                result = handler.request(arena, method, p);
            }
        }
        if (mdzx.firstDocRange(result, uri)) |range| {
            if (mdzx.bindingField(&view, range)) |field| {
                p.position = field;
                result = handler.request(arena, method, p);
            }
        }
    }
    return mdzx.mapResult(arena, &view, uri, result, mapping != .ranges) catch null;
}

fn zxServerCapabilities(position_encoding: lsp.types.flat.PositionEncodingKind) lsp.types.flat.ServerCapabilities {
    return .{
        .positionEncoding = position_encoding,
        .textDocumentSync = .{
            .text_document_sync_options = .{
                .openClose = true,
                .change = .Incremental,
                .save = .{ .bool = true },
            },
        },
        .hoverProvider = .{ .bool = true },
        .completionProvider = .{
            .triggerCharacters = &.{ "<", "/", " ", "@", "\"" },
        },
        .documentFormattingProvider = .{ .bool = true },
    };
}

fn mergeCapabilities(
    arena: std.mem.Allocator,
    base: lsp.types.flat.ServerCapabilities,
    zx: lsp.types.flat.ServerCapabilities,
) error{OutOfMemory}!lsp.types.flat.ServerCapabilities {
    var merged = base;
    if (zx.positionEncoding) |enc| merged.positionEncoding = enc;
    if (zx.textDocumentSync) |sync| merged.textDocumentSync = sync;
    if (zx.hoverProvider) |hover| merged.hoverProvider = hover;
    if (zx.completionProvider) |completion| {
        if (base.completionProvider) |backing| {
            // Keep backing options and union trigger chars so `.`/`:` still trigger.
            var opts = backing;
            opts.triggerCharacters = try unionStrings(arena, backing.triggerCharacters orelse &.{}, completion.triggerCharacters orelse &.{});
            merged.completionProvider = opts;
        } else merged.completionProvider = completion;
    }
    if (zx.documentFormattingProvider) |fmt| merged.documentFormattingProvider = fmt;
    return merged;
}

fn unionStrings(arena: std.mem.Allocator, a: []const []const u8, b: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, a);
    outer: for (b) |item| {
        for (out.items) |existing| if (std.mem.eql(u8, existing, item)) continue :outer;
        try out.append(arena, item);
    }
    return out.items;
}

// -- Lifecycle handlers --

pub fn initialize(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.InitializeParams,
) lsp.types.flat.InitializeResult {
    const client_encoding = choosePositionEncodingKind(params);
    handler.offset_encoding = toOffsetEncoding(client_encoding);
    handler.checker.encoding = handler.offset_encoding;

    var backing_request = params;
    if (backing_request.capabilities.textDocument) |*text_document| {
        text_document.publishDiagnostics = null;
    }
    if (backing_request.capabilities.general) |*general| {
        general.positionEncodings = &.{client_encoding};
    }

    const zx_caps = zxServerCapabilities(client_encoding);

    // initialize is non-optional; ask backing via a specialized path.
    var backing_result: lsp.types.flat.InitializeResult = .{
        .serverInfo = .{ .name = "ziex", .version = zx_info.version },
        .capabilities = .{},
    };
    handler.vtable.request(
        handler.ptr,
        arena,
        "initialize",
        @ptrCast(&backing_request),
        @ptrCast(&backing_result),
    ) catch {};

    backing_result.serverInfo = .{ .name = "ziex", .version = zx_info.version };
    backing_result.capabilities = mergeCapabilities(arena, backing_result.capabilities, zx_caps) catch backing_result.capabilities;
    return backing_result;
}

fn choosePositionEncodingKind(params: lsp.types.flat.InitializeParams) lsp.types.flat.PositionEncodingKind {
    if (params.capabilities.general) |general| {
        if (general.positionEncodings) |encodings| {
            for (encodings) |encoding| {
                if (encoding == .@"utf-16") return .@"utf-16";
            }
            for (encodings) |encoding| {
                if (encoding == .@"utf-8") return .@"utf-8";
            }
            for (encodings) |encoding| {
                switch (encoding) {
                    .@"utf-32" => return .@"utf-32",
                    .custom_value => return .@"utf-16",
                    else => {},
                }
            }
        }
    }

    return .@"utf-16";
}

fn toOffsetEncoding(encoding: lsp.types.flat.PositionEncodingKind) lsp.offsets.Encoding {
    return switch (encoding) {
        .@"utf-8" => .@"utf-8",
        .@"utf-16" => .@"utf-16",
        .@"utf-32" => .@"utf-32",
        .custom_value => .@"utf-16",
    };
}

pub fn initialized(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.InitializedParams,
) void {
    handler.notify(arena, "initialized", params);
}

pub fn shutdown(
    handler: *Handler,
    arena: std.mem.Allocator,
    _: void,
) ?void {
    return handler.request(arena, "shutdown", {});
}

pub fn exit(
    handler: *Handler,
    arena: std.mem.Allocator,
    _: void,
) void {
    handler.notify(arena, "exit", {});
}

// -- Document sync --

pub fn @"textDocument/didOpen"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidOpenTextDocumentParams,
) !void {
    const document = params.textDocument;
    if (!isZxUri(document.uri)) {
        handler.notify(arena, "textDocument/didOpen", params);
        return handler.shadowChanged(arena, document.uri);
    }
    handler.notify(arena, "textDocument/didOpen", .{ .textDocument = .{
        .uri = document.uri,
        .languageId = .{ .custom_value = "zig" },
        .version = document.version,
        .text = try handler.update(arena, document.uri, document.text),
    } });
}

pub fn @"textDocument/didChange"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidChangeTextDocumentParams,
) !void {
    const uri = params.textDocument.uri;
    if (!isZxUri(uri)) {
        handler.notify(arena, "textDocument/didChange", params);
        return handler.shadowChanged(arena, uri);
    }

    var source: []const u8 = if (handler.documents.get(uri)) |doc| doc.source else "";
    for (params.contentChanges) |change| {
        source = switch (change) {
            .text_document_content_change_whole_document => |whole| whole.text,
            .text_document_content_change_partial => |partial| text.applyIncrementalChange(
                arena,
                source,
                partial.range,
                partial.text,
                handler.offset_encoding,
            ) catch |err| switch (err) {
                error.InvalidRange => continue,
                error.OutOfMemory => |e| return e,
            },
        };
    }
    const view = try handler.update(arena, uri, source);
    handler.notify(arena, "textDocument/didChange", .{
        .textDocument = params.textDocument,
        .contentChanges = &.{.{ .text_document_content_change_whole_document = .{ .text = view } }},
    });
}

pub fn @"textDocument/didSave"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidSaveTextDocumentParams,
) !void {
    // Compile errors (route signatures, server handler registration, ...) need a build.
    if (uriToPath(params.textDocument.uri)) |path| handler.checker.request(path);
    var p = params;
    // ZLS has its view of the file from `didChange`.
    if (isZxUri(params.textDocument.uri)) p.text = null;
    handler.notify(arena, "textDocument/didSave", p);
}

pub fn @"textDocument/didClose"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidCloseTextDocumentParams,
) !void {
    if (handler.documents.fetchRemove(params.textDocument.uri)) |removed| {
        handler.checker.close(params.textDocument.uri);
        handler.allocator.free(removed.key);
        var doc = removed.value;
        doc.deinit(handler.allocator);
    }
    handler.notify(arena, "textDocument/didClose", params);
    handler.shadowChanged(arena, params.textDocument.uri);
}

// -- Request handlers --

pub fn @"textDocument/hover"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.HoverParams,
) ?lsp.types.flat.Hover {
    const uri = params.textDocument.uri;
    const encoding = handler.offset_encoding;
    const doc = handler.documents.getPtr(uri) orelse return handler.request(arena, "textDocument/hover", params);
    const offset = doc.offsetAt(params.position, encoding) orelse return null;
    if (!doc.isZig(offset)) {
        const hover = handler.propHover(arena, uri, doc, offset) orelse
            (html_hover.hover(arena, &doc.tree, offset) catch null) orelse return null;
        return .{
            .contents = .{ .markup_content = .{ .kind = .markdown, .value = hover.markdown } },
            .range = doc.rangeOf(hover.span, encoding),
        };
    }

    const view = doc.asMdzx(encoding) orelse return handler.request(arena, "textDocument/hover", params);
    var p = params;
    p.position = view.toViewPosition(params.position) orelse return null;
    var result = handler.request(arena, "textDocument/hover", p) orelse {
        p.position = mdzx.fieldAccessAt(&view, p.position) orelse return null;
        var field = handler.request(arena, "textDocument/hover", p) orelse return null;
        field.range = null;
        return field;
    };
    if (result.range) |range| result.range = view.toSourceRange(range);
    return result;
}

fn propHover(handler: *Handler, arena: std.mem.Allocator, uri: []const u8, doc: *const Document, offset: u32) ?html_hover.Hover {
    var r = handler.propsResolver(arena, uri, doc) orelse return null;
    const at = props.propAt(&r, &doc.tree, offset) orelse return null;
    return .{ .markdown = at.component.fieldMarkdown(arena, at.field) catch return null, .span = at.span };
}

pub fn @"textDocument/completion"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.CompletionParams,
) lsp.ResultType("textDocument/completion") {
    const uri = params.textDocument.uri;
    const doc = handler.documents.getPtr(uri) orelse return handler.request(arena, "textDocument/completion", params);
    const offset = doc.offsetAt(params.position, handler.offset_encoding) orelse return null;
    var r = handler.propsResolver(arena, uri, doc);
    if (html_complete.complete(arena, &doc.tree, offset, if (r) |*x| x else null) catch null) |result| return result;
    if (!doc.isZig(offset)) return null;

    const view = doc.asMdzx(handler.offset_encoding);
    var p = params;
    if (view) |v| p.position = v.toViewPosition(params.position) orelse return null;
    var result = handler.request(arena, "textDocument/completion", p);
    if (view) |v| mdzx.mapCompletion(&v, uri, &result);
    // The name of a component.
    if (doc.tree.codeAt(offset) == null) return html_complete.onlyTags(arena, result) catch null;
    return result;
}

pub fn @"textDocument/signatureHelp"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.SignatureHelpParams,
) lsp.ResultType("textDocument/signatureHelp") {
    return handler.requestAt(arena, "textDocument/signatureHelp", params, .ranges);
}

pub fn @"textDocument/definition"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DefinitionParams,
) lsp.ResultType("textDocument/definition") {
    return handler.requestAt(arena, "textDocument/definition", params, .lookup);
}

pub fn @"textDocument/typeDefinition"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.TypeDefinitionParams,
) lsp.ResultType("textDocument/typeDefinition") {
    return handler.requestAt(arena, "textDocument/typeDefinition", params, .lookup);
}

pub fn @"textDocument/implementation"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.ImplementationParams,
) lsp.ResultType("textDocument/implementation") {
    return handler.requestAt(arena, "textDocument/implementation", params, .locations);
}

pub fn @"textDocument/declaration"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DeclarationParams,
) lsp.ResultType("textDocument/declaration") {
    return handler.requestAt(arena, "textDocument/declaration", params, .lookup);
}

pub fn @"textDocument/prepareRename"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.PrepareRenameParams,
) lsp.ResultType("textDocument/prepareRename") {
    return handler.requestAt(arena, "textDocument/prepareRename", params, .ranges);
}

pub fn @"textDocument/rename"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.RenameParams,
) lsp.ResultType("textDocument/rename") {
    return handler.requestAt(arena, "textDocument/rename", params, .locations);
}

pub fn @"textDocument/references"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.ReferenceParams,
) lsp.ResultType("textDocument/references") {
    return handler.requestAt(arena, "textDocument/references", params, .locations);
}

pub fn @"textDocument/documentHighlight"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DocumentHighlightParams,
) lsp.ResultType("textDocument/documentHighlight") {
    return handler.requestAt(arena, "textDocument/documentHighlight", params, .ranges);
}

pub fn @"textDocument/willSaveWaitUntil"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.WillSaveTextDocumentParams,
) ?[]const lsp.types.flat.TextEdit {
    if (mdzx.isMdzxUri(params.textDocument.uri)) return null;
    return handler.request(arena, "textDocument/willSaveWaitUntil", params);
}

pub fn @"textDocument/semanticTokens/full"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.SemanticTokensParams,
) error{OutOfMemory}!?lsp.types.flat.SemanticTokens {
    const from_zls = handler.request(arena, "textDocument/semanticTokens/full", params);
    const doc = handler.documents.getPtr(params.textDocument.uri) orelse return from_zls;
    const merged = try markup_tokens.merge(arena, &doc.tree, if (from_zls) |t| t.data else &.{}, handler.offset_encoding);
    if (doc.asMdzx(handler.offset_encoding)) |view| {
        return .{ .resultId = null, .data = try mdzx.remapTokens(arena, &view, merged) };
    }
    return .{ .resultId = if (from_zls) |t| t.resultId else null, .data = merged };
}

pub fn @"textDocument/semanticTokens/range"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.SemanticTokensRangeParams,
) ?lsp.types.flat.SemanticTokens {
    if (mdzx.isMdzxUri(params.textDocument.uri)) return null;
    return handler.request(arena, "textDocument/semanticTokens/range", params);
}

pub fn @"textDocument/inlayHint"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.InlayHintParams,
) error{OutOfMemory}!?[]const lsp.types.flat.InlayHint {
    const encoding = handler.offset_encoding;
    const doc = handler.documents.getPtr(params.textDocument.uri) orelse return handler.request(arena, "textDocument/inlayHint", params);
    const source = doc.tree.source;
    var p = params;
    if (doc.mapped != null) p.range = .{ .start = .{ .line = 0, .character = 0 }, .end = text.offsetToPosition(source, source.len, encoding) };

    var hints: std.ArrayList(lsp.types.flat.InlayHint) = .empty;
    for (handler.request(arena, "textDocument/inlayHint", p) orelse return null) |hint| {
        const offset: u32 = @intCast(text.positionToOffset(source, hint.position, encoding));
        const in_block = for (doc.tree.root.blocks) |block| {
            if (block.span.contains(offset)) break true;
        } else false;
        if (!in_block) try hints.append(arena, hint);
    }
    const view = doc.asMdzx(encoding) orelse return hints.items;
    return try mdzx.keepMapped(arena, &view, params.textDocument.uri, lsp.types.flat.InlayHint, hints.items, false);
}

pub fn @"textDocument/documentSymbol"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DocumentSymbolParams,
) lsp.ResultType("textDocument/documentSymbol") {
    const result = handler.request(arena, "textDocument/documentSymbol", params);
    const view = handler.mdzxDoc(params.textDocument.uri) orelse return result;
    return mdzx.mapResult(arena, &view, params.textDocument.uri, result, false) catch null;
}

// Of an `.mdzx` file only the frontmatter; its Markdown is left as written.
pub fn @"textDocument/formatting"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DocumentFormattingParams,
) error{OutOfMemory}!?[]const lsp.types.flat.TextEdit {
    const uri = params.textDocument.uri;
    const doc = handler.documents.getPtr(uri) orelse return handler.request(arena, "textDocument/formatting", params);
    const span: lang.Parse.Span = if (doc.mapped == null)
        .{ .start = 0, .end = @intCast(doc.source.len) }
    else
        lang.Markdown.frontmatterSpan(doc.source) orelse return null;

    const source = try arena.dupeSentinel(u8, doc.source[span.start..span.end], 0);
    const result = lang.Ast.fmt(arena, source) catch |err| {
        std.log.err("could not format {s}: {t}", .{ uri, err });
        return null;
    };
    const formatted = result.source orelse return null;
    if (std.mem.eql(u8, formatted, source)) return null;
    return try arena.dupe(lsp.types.flat.TextEdit, &.{.{
        .range = .{
            .start = text.offsetToPosition(doc.source, span.start, handler.offset_encoding),
            .end = text.offsetToPosition(doc.source, span.end, handler.offset_encoding),
        },
        .newText = formatted,
    }});
}

pub fn @"textDocument/codeAction"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.CodeActionParams,
) error{OutOfMemory}!lsp.ResultType("textDocument/codeAction") {
    const uri = params.textDocument.uri;
    const view = handler.mdzxDoc(uri) orelse return handler.request(arena, "textDocument/codeAction", params);
    var p = params;
    p.range = view.toViewRange(params.range) orelse return null;
    var diagnostics: std.ArrayList(lsp.types.flat.Diagnostic) = .empty;
    for (params.context.diagnostics) |diagnostic| {
        var d = diagnostic;
        d.range = view.toViewRange(d.range) orelse continue;
        try diagnostics.append(arena, d);
    }
    p.context.diagnostics = diagnostics.items;
    const result = handler.request(arena, "textDocument/codeAction", p);
    return mdzx.mapResult(arena, &view, uri, result, true) catch null;
}

pub fn @"textDocument/foldingRange"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.FoldingRangeParams,
) error{OutOfMemory}!?[]const lsp.types.flat.FoldingRange {
    const ranges = handler.request(arena, "textDocument/foldingRange", params) orelse return null;
    const view = handler.mdzxDoc(params.textDocument.uri) orelse return ranges;
    var out: std.ArrayList(lsp.types.flat.FoldingRange) = .empty;
    for (ranges) |range| {
        var fold = range;
        fold.startLine = viewLineToSource(&view, range.startLine) orelse continue;
        fold.endLine = viewLineToSource(&view, range.endLine) orelse continue;
        fold.startCharacter = null;
        fold.endCharacter = null;
        if (fold.endLine > fold.startLine) try out.append(arena, fold);
    }
    return out.items;
}

// Goes by the first non-blank byte of the line.
fn viewLineToSource(view: *const mdzx.Doc, line: u32) ?u32 {
    const start = text.positionToOffset(view.view(), .{ .line = line, .character = 0 }, .@"utf-8");
    const offset = std.mem.findNonePos(u8, view.view(), start, " \t") orelse return null;
    const source_offset = view.mapped.toSrc(offset) orelse return null;
    return text.offsetToPosition(view.source, source_offset, .@"utf-8").line;
}

fn mdzxDoc(handler: *Handler, uri: []const u8) ?mdzx.Doc {
    const doc = handler.documents.getPtr(uri) orelse return null;
    return doc.asMdzx(handler.offset_encoding);
}

pub fn @"textDocument/selectionRange"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.SelectionRangeParams,
) ?[]const lsp.types.flat.SelectionRange {
    if (mdzx.isMdzxUri(params.textDocument.uri)) return null;
    return handler.request(arena, "textDocument/selectionRange", params);
}

pub fn @"workspace/didChangeWatchedFiles"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidChangeWatchedFilesParams,
) !void {
    handler.notify(arena, "workspace/didChangeWatchedFiles", params);
    for (params.changes) |change| handler.shadowChanged(arena, change.uri);
}

pub fn @"workspace/didChangeWorkspaceFolders"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidChangeWorkspaceFoldersParams,
) !void {
    handler.notify(arena, "workspace/didChangeWorkspaceFolders", params);
}

pub fn @"workspace/didChangeConfiguration"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidChangeConfigurationParams,
) !void {
    handler.notify(arena, "workspace/didChangeConfiguration", params);
    // The modules may have changed, and with them the props of their components.
    var it = handler.documents.iterator();
    while (it.next()) |entry| {
        handler.diagnose(entry.key_ptr.*, entry.value_ptr) catch |err| std.log.warn("could not diagnose {s}: {t}", .{ entry.key_ptr.*, err });
    }
}

pub fn onResponse(
    handler: *Handler,
    arena: std.mem.Allocator,
    response: lsp.JsonRPCMessage.Response,
) void {
    handler.vtable.onResponse(handler.ptr, arena, response);
}
