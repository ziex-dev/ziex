const Handler = @This();

const std = @import("std");
const builtin = @import("builtin");
const lsp = @import("lsp");
const lang = @import("lang");
const zx_info = @import("zx_info");
const html_hover = @import("features/hover.zig");
const html_complete = @import("features/autocomplete.zig");
const props = @import("features/props.zig");
const text = @import("text.zig");
const markup_tokens = @import("features/markup_tokens.zig");
const mdzx = @import("mdzx.zig");
pub const Zls = @import("Handler/Zls.zig");
pub const Checker = @import("Handler/Checker.zig");

const ByteRange = struct {
    start: usize,
    end: usize,
};

const Document = struct {
    zig_uri: []const u8,
    source: []const u8,
    zx_block_ranges: []const ByteRange,
    /// `.mdzx` only: the transpiled ZX that ZLS sees, with its source segments.
    mdzx: ?lang.Markdown.Mapped = null,

    fn deinit(self: *Document, allocator: std.mem.Allocator) void {
        allocator.free(self.zig_uri);
        allocator.free(self.source);
        allocator.free(self.zx_block_ranges);
        if (self.mdzx) |*m| m.deinit(allocator);
    }
};

/// Type-erased backing language server (typically ZLS).
/// ZX-specific features live on `Handler`; Zig IDE features go through this vtable.
pub const VTable = struct {
    destroy: *const fn (ptr: *anyopaque) void,

    /// Handle an LSP request. Write the result into `result` (typed as `lsp.ResultType(method)`).
    /// Noop implementations leave `result` untouched (caller pre-fills a null/empty default).
    request: *const fn (
        ptr: *anyopaque,
        arena: std.mem.Allocator,
        method: []const u8,
        params: *const anyopaque,
        result: *anyopaque,
    ) anyerror!void,

    /// Handle an LSP notification.
    notification: *const fn (
        ptr: *anyopaque,
        arena: std.mem.Allocator,
        method: []const u8,
        params: *const anyopaque,
    ) anyerror!void,

    /// Forward a JSON-RPC response from the client (e.g. workspace/configuration).
    onResponse: *const fn (
        ptr: *anyopaque,
        arena: std.mem.Allocator,
        response: lsp.JsonRPCMessage.Response,
    ) void,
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

pub const noop_vtable: VTable = .{
    .destroy = destroyNoop,
    .request = requestNoop,
    .notification = notificationNoop,
    .onResponse = onResponseNoop,
};

/// Sentinel backing used when no Zig language server is attached.
pub const noop_ptr: *anyopaque = @ptrFromInt(std.math.maxInt(usize));

allocator: std.mem.Allocator,
transport: *lsp.Transport,
io: std.Io,
offset_encoding: lsp.offsets.Encoding,
zx_files: std.StringHashMap(Document),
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
        .zx_files = std.StringHashMap(Document).init(allocator),
        .checker = .init(allocator, io, transport),
        .ptr = noop_ptr,
        .vtable = &noop_vtable,
    };
}

/// Attach a backing LSP (e.g. ZLS). Replaces any previous backing.
pub fn setBacking(handler: *Handler, ptr: *anyopaque, vtable: *const VTable) void {
    if (handler.ptr != noop_ptr) {
        handler.vtable.destroy(handler.ptr);
    }
    handler.ptr = ptr;
    handler.vtable = vtable;
}

pub fn deinit(handler: *Handler) void {
    handler.checker.deinit();
    var it = handler.zx_files.iterator();
    while (it.next()) |entry| {
        handler.allocator.free(entry.key_ptr.*);
        entry.value_ptr.deinit(handler.allocator);
    }
    handler.zx_files.deinit();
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

fn sendRequestSync(
    handler: *Handler,
    arena: std.mem.Allocator,
    comptime method: []const u8,
    params: lsp.ParamsType(method),
) !lsp.ResultType(method) {
    var result: lsp.ResultType(method) = emptyResult(lsp.ResultType(method));
    try handler.vtable.request(handler.ptr, arena, method, @ptrCast(&params), @ptrCast(&result));
    return result;
}

fn sendNotificationSync(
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

/// The open `.mdzx` document at `uri`, when it transpiled.
fn mdzxDoc(handler: *Handler, uri: []const u8) ?mdzx.Doc {
    if (!mdzx.isMdzxUri(uri)) return null;
    const state = handler.zx_files.get(uri) orelse return null;
    return .{ .source = state.source, .mapped = state.mdzx orelse return null, .encoding = handler.offset_encoding };
}

/// The text ZLS gets for a `.zx`/`.mdzx` document.
fn backingText(handler: *Handler, arena: std.mem.Allocator, uri: []const u8, source: []const u8) ![]const u8 {
    if (mdzx.isMdzxUri(uri)) {
        const doc = handler.mdzxDoc(uri) orelse return "";
        return text.zlsView(arena, doc.view());
    }
    return text.zlsView(arena, source);
}

fn toZigUri(allocator: std.mem.Allocator, zx_uri: []const u8) ![]const u8 {
    return allocator.dupe(u8, zx_uri);
}

fn getZlsUri(handler: *Handler, uri: []const u8) []const u8 {
    _ = handler;
    return uri;
}

fn getEditorUri(handler: *Handler, uri: []const u8) []const u8 {
    _ = handler;
    return uri;
}

fn isByteSlice(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |pointer| pointer.size == .slice and pointer.child == u8 and pointer.attrs.@"const",
        else => false,
    };
}

fn fieldLooksLikeUri(comptime name: []const u8) bool {
    return std.mem.eql(u8, name, "uri") or std.mem.find(u8, name, "Uri") != null;
}

fn remapUrisInValue(handler: *Handler, value: anytype) void {
    const T = @TypeOf(value.*);
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_names, info.field_types) |field_name, field_type| {
            const field_ptr = &@field(value.*, field_name);
            if (comptime fieldLooksLikeUri(field_name) and isByteSlice(field_type)) {
                @constCast(field_ptr).* = handler.getEditorUri(field_ptr.*);
            } else {
                handler.remapUrisInValue(field_ptr);
            }
        },
        .@"union" => |info| {
            if (info.tag_type) |Tag| {
                switch (value.*) {
                    inline else => |*payload, tag| {
                        _ = @as(Tag, tag);
                        handler.remapUrisInValue(payload);
                    },
                }
            }
        },
        .optional => {
            if (value.*) |*payload| handler.remapUrisInValue(payload);
        },
        .pointer => |pointer| switch (pointer.size) {
            .slice => {
                if (pointer.child == u8) return;
                for (value.*) |*item| handler.remapUrisInValue(item);
            },
            else => {},
        },
        else => {},
    }
}

fn remapResponseUris(handler: *Handler, result: anytype) @TypeOf(result) {
    var remapped = result;
    handler.remapUrisInValue(&remapped);
    return remapped;
}

fn uriToPath(uri: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, uri, "file://")) return uri[7..];
    return null;
}

/// For each @import("*.zx") in source, ensure the referenced .zx file is opened in the backing LSP.
fn openZxImportsInBacking(handler: *Handler, arena: std.mem.Allocator, document_uri: []const u8, source: []const u8) void {
    const doc_path = uriToPath(document_uri) orelse return;
    const doc_dir = std.Io.Dir.path.dirname(doc_path) orelse return;

    const needle = "@import(\"";
    var pos: usize = 0;
    while (std.mem.findPos(u8, source, pos, needle)) |start| {
        const path_start = start + needle.len;
        if (std.mem.findPos(u8, source, path_start, "\")")) |path_end| {
            const import_path = source[path_start..path_end];
            if (std.mem.endsWith(u8, import_path, ".zx") or std.mem.endsWith(u8, import_path, ".mdzx")) {
                handler.ensureZxFileOpenInBacking(arena, doc_dir, import_path);
            }
            pos = path_end + 2;
        } else break;
    }
}

fn ensureZxFileOpenInBacking(handler: *Handler, arena: std.mem.Allocator, doc_dir: []const u8, rel_path: []const u8) void {
    const joined = std.Io.Dir.path.join(handler.allocator, &.{ doc_dir, rel_path }) catch return;
    defer handler.allocator.free(joined);

    const resolved_path = switch (builtin.os.tag) {
        .wasi, .freestanding => handler.allocator.dupe(u8, joined) catch return,
        else => std.Io.Dir.cwd().realPathFileAlloc(handler.io, joined, handler.allocator) catch return,
    };
    defer handler.allocator.free(resolved_path);

    const zx_uri = handler.allocator.print("file://{s}", .{resolved_path}) catch return;
    defer handler.allocator.free(zx_uri);

    if (handler.zx_files.contains(zx_uri)) return;

    const content = std.Io.Dir.cwd().readFileAlloc(handler.io, resolved_path, handler.allocator, .limited(4 * 1024 * 1024)) catch return;
    defer handler.allocator.free(content);

    handler.storeAndDiagnose(zx_uri, content);

    const zig_uri = handler.getZlsUri(zx_uri);

    const source_z = handler.allocator.dupeSentinel(u8, content, 0) catch return;
    defer handler.allocator.free(source_z);

    const import_lang: lang.Parse.Language = if (mdzx.isMdzxUri(zx_uri)) .mdzx else .zx;
    var parse_result = lang.Ast.parse(handler.allocator, source_z, .{ .lang = import_lang }) catch null;
    defer if (parse_result) |*r| r.deinit(handler.allocator);

    const backing_text: []const u8 = if (parse_result) |r| r.zig_source else content;

    handler.openZxImportsInBacking(arena, zx_uri, content);

    handler.sendNotificationSync(arena, "textDocument/didOpen", .{
        .textDocument = .{
            .uri = zig_uri,
            .languageId = .{ .custom_value = "zig" },
            .version = @as(i32, 0),
            .text = backing_text,
        },
    });
}

fn storeAndDiagnose(handler: *Handler, uri: []const u8, source: []const u8) void {
    if (mdzx.isMdzxUri(uri)) return handler.storeAndDiagnoseMdzx(uri, source);
    const source_z = handler.allocator.dupeSentinel(u8, source, 0) catch return;
    defer handler.allocator.free(source_z);

    var result = lang.Ast.parse(handler.allocator, source_z, .{ .map = .inlined }) catch return;
    defer result.deinit(handler.allocator);

    handler.publishZxDiagnostics(uri, source, &result) catch {};

    const zx_block_ranges = handler.collectZxBlockRanges(source) catch (handler.allocator.alloc(ByteRange, 0) catch return);

    const zig_uri = toZigUri(handler.allocator, uri) catch return;
    const uri_key = handler.allocator.dupe(u8, uri) catch {
        handler.allocator.free(zx_block_ranges);
        handler.allocator.free(zig_uri);
        return;
    };
    const source_owned = handler.allocator.dupe(u8, source) catch {
        handler.allocator.free(zx_block_ranges);
        handler.allocator.free(zig_uri);
        handler.allocator.free(uri_key);
        return;
    };

    handler.putState(uri, .{
        .zig_uri = zig_uri,
        .source = source_owned,
        .zx_block_ranges = zx_block_ranges,
    }, uri_key);
}

fn putState(handler: *Handler, uri: []const u8, state: Document, uri_key: []const u8) void {
    if (handler.zx_files.fetchRemove(uri)) |old| {
        handler.allocator.free(old.key);
        var old_state = old.value;
        old_state.deinit(handler.allocator);
    }
    handler.zx_files.put(uri_key, state) catch {
        var s = state;
        s.deinit(handler.allocator);
        handler.allocator.free(uri_key);
    };
}

/// Diagnoses an `.mdzx` document: block syntax errors, transpile errors, then
/// ZX and AstGen errors of its view that land in the source.
fn storeAndDiagnoseMdzx(handler: *Handler, uri: []const u8, source: []const u8) void {
    var aa = std.heap.ArenaAllocator.init(handler.allocator);
    defer aa.deinit();
    const arena = aa.allocator();
    const encoding = handler.offset_encoding;

    var diags = std.ArrayList(lsp.types.flat.Diagnostic).empty;

    if (lang.Markdown.syntaxErrors(arena, source)) |errors| {
        for (errors) |e| {
            const line_end = std.mem.findScalarPos(u8, source, e.start, '\n') orelse source.len;
            diags.append(arena, .{
                .range = .{
                    .start = text.offsetToPosition(source, e.start, encoding),
                    .end = text.offsetToPosition(source, @max(e.start, @min(e.end, line_end)), encoding),
                },
                .severity = .Error,
                .source = "mdzx",
                .message = .{ .string = "Invalid MDZX syntax. A line that starts with an element is ZX; wrap prose that starts with one in <p>...</p>." },
            }) catch {};
        }
    } else |_| {}

    var mapped: ?lang.Markdown.Mapped = lang.Markdown.transpileMapped(handler.allocator, source, .{}) catch |err| blk: {
        const message = switch (err) {
            error.UserDeclaredRender => "MDZX files must not declare `render`; the markdown body becomes `render`.",
            else => "Could not transpile this MDZX file.",
        };
        diags.append(arena, .{
            .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 3 } },
            .severity = .Error,
            .source = "mdzx",
            .message = .{ .string = message },
        }) catch {};
        break :blk null;
    };

    if (mapped) |m| {
        const doc: mdzx.Doc = .{ .source = source, .mapped = m, .encoding = encoding };
        if (arena.dupeSentinel(u8, m.source, 0)) |view_z| {
            if (lang.Ast.parse(handler.allocator, view_z, .{ .map = .inlined })) |parsed| {
                var result = parsed;
                defer result.deinit(handler.allocator);
                for (result.diagnostics.items) |d| {
                    var sd = mdzx.sourceDiagnostic(&doc, d) orelse continue;
                    // The parse result owns the message and is freed before publishing.
                    sd.message = arena.dupe(u8, sd.message) catch continue;
                    diags.append(arena, toLspDiagnostic(source, sd, "zx", encoding)) catch {};
                }
                const zig_diags = collectAstCheckDiagnostics(arena, &result) catch &.{};
                for (zig_diags) |d| {
                    if (mdzx.sourceDiagnostic(&doc, d)) |sd| diags.append(arena, toLspDiagnostic(source, sd, "zig", encoding)) catch {};
                }
            } else |_| {}
        } else |_| {}
    }

    handler.checker.publish(uri, diags.items);

    const view: []const u8 = if (mapped) |m| m.source else "";
    const zx_block_ranges = handler.collectZxBlockRanges(view) catch (handler.allocator.alloc(ByteRange, 0) catch return);
    const zig_uri = toZigUri(handler.allocator, uri) catch return;
    const uri_key = handler.allocator.dupe(u8, uri) catch return;
    const source_owned = handler.allocator.dupe(u8, source) catch return;
    handler.putState(uri, .{
        .zig_uri = zig_uri,
        .source = source_owned,
        .zx_block_ranges = zx_block_ranges,
        .mdzx = mapped,
    }, uri_key);
    mapped = null;
}

fn collectZxBlockRanges(handler: *Handler, source: []const u8) ![]const ByteRange {
    var parse = try lang.Parse.parse(handler.allocator, source, .zx);
    defer parse.deinit(handler.allocator);

    var ranges = std.ArrayList(ByteRange).empty;
    defer ranges.deinit(handler.allocator);

    try collectZxBlockRangesNode(parse.tree.rootNode(), &ranges, handler.allocator);
    return try ranges.toOwnedSlice(handler.allocator);
}

fn collectZxBlockRangesNode(node: anytype, ranges: *std.ArrayList(ByteRange), allocator: std.mem.Allocator) !void {
    if (lang.Parse.NodeKind.fromNode(node) == .zx_block) {
        try ranges.append(allocator, .{
            .start = node.startByte(),
            .end = node.endByte(),
        });
        return;
    }

    const child_count = node.childCount();
    var i: u32 = 0;
    while (i < child_count) : (i += 1) {
        const child = node.child(i) orelse continue;
        try collectZxBlockRangesNode(child, ranges, allocator);
    }
}

fn offsetInAnyRange(offset: usize, ranges: []const ByteRange) bool {
    for (ranges) |range| {
        if (offset >= range.start and offset < range.end) return true;
    }
    return false;
}

fn filterInlayHintsForZxBlocks(
    arena: std.mem.Allocator,
    hints: []const lsp.types.flat.InlayHint,
    state: *const Document,
    encoding: lsp.offsets.Encoding,
) ![]const lsp.types.flat.InlayHint {
    if (hints.len == 0 or state.zx_block_ranges.len == 0) return hints;

    var filtered = std.ArrayList(lsp.types.flat.InlayHint).empty;
    defer filtered.deinit(arena);
    try filtered.ensureTotalCapacity(arena, hints.len);

    for (hints) |hint| {
        const offset = text.positionToOffset(state.source, hint.position, encoding);

        if (offsetInAnyRange(offset, state.zx_block_ranges)) continue;
        try filtered.append(arena, hint);
    }

    return try filtered.toOwnedSlice(arena);
}

/// Run AstGen on the transpiled Zig (as `zig ast-check` / ZLS would) and map
/// its errors (unused locals, redeclarations, ...) back to `.zx` positions.
/// ZLS only sees raw `.zx` text it cannot parse, so it can't report these itself.
fn collectAstCheckDiagnostics(arena: std.mem.Allocator, result: *const lang.Ast.ParseResult) ![]const lang.Ast.check.Diagnostic {
    if (result.diagnostics.hasErrors() or result.zig_ast.errors.len != 0) return &.{};
    const map = result.sourcemap orelse return &.{};

    const tree = result.zig_ast;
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

fn publishZxDiagnostics(handler: *Handler, uri: []const u8, source: []const u8, result: *const lang.Ast.ParseResult) !void {
    var aa = std.heap.ArenaAllocator.init(handler.allocator);
    defer aa.deinit();
    const arena = aa.allocator();

    const zx_diags = result.diagnostics.items;
    const zig_diags = collectAstCheckDiagnostics(arena, result) catch &.{};
    const prop_diags: []const lang.Ast.check.Diagnostic = blk: {
        var r = handler.propsResolver(arena, uri, source) orelse break :blk &.{};
        break :blk props.check(arena, &r, source) catch &.{};
    };

    const encoding = handler.offset_encoding;
    var lsp_diags: std.ArrayList(lsp.types.flat.Diagnostic) = .empty;
    for (zx_diags) |d| try lsp_diags.append(arena, toLspDiagnostic(source, d, "zx", encoding));
    for (zig_diags) |d| try lsp_diags.append(arena, toLspDiagnostic(source, d, "zig", encoding));
    for (prop_diags) |d| try lsp_diags.append(arena, toLspDiagnostic(source, d, "zx", encoding));

    handler.checker.publish(uri, lsp_diags.items);
}

/// Resolves component props for the `.zx` document at `uri`, reading its imports.
fn propsResolver(handler: *Handler, arena: std.mem.Allocator, uri: []const u8, source: []const u8) ?props.Resolver {
    if (mdzx.isMdzxUri(uri)) return null;
    return props.Resolver.init(arena, uriToPath(uri) orelse "", source, .{ .ctx = handler, .readFn = readImport }) catch null;
}

fn readImport(ctx: *anyopaque, arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const handler: *Handler = @ptrCast(@alignCast(ctx));
    const uri = arena.print("file://{s}", .{path}) catch return null;
    if (handler.zx_files.get(uri)) |doc| return doc.source;
    return std.Io.Dir.cwd().readFileAlloc(handler.io, path, arena, .limited(4 << 20)) catch null;
}

fn toLspDiagnostic(
    source: []const u8,
    d: lang.Ast.check.Diagnostic,
    diag_source: []const u8,
    encoding: lsp.offsets.Encoding,
) lsp.types.flat.Diagnostic {
    return .{
        .range = .{
            .start = text.byteColumnToPosition(source, d.start_line, d.start_column, encoding),
            .end = text.byteColumnToPosition(source, d.end_line, d.end_column, encoding),
        },
        .severity = switch (d.severity) {
            .err => .Error,
            .warning => .Warning,
        },
        .source = diag_source,
        .message = .{ .string = d.message },
    };
}

fn remapUri(handler: *Handler, comptime T: type, params: T) T {
    if (!isZxUri(params.textDocument.uri)) return params;
    var new_params = params;
    new_params.textDocument = .{ .uri = handler.getZlsUri(params.textDocument.uri) };
    return new_params;
}

/// `params` at the view position of an `.mdzx` document; null in prose.
fn viewParams(doc: *const mdzx.Doc, params: anytype) ?@TypeOf(params) {
    var p = params;
    p.position = doc.toViewPosition(params.position) orelse return null;
    return p;
}

/// A position request on an `.mdzx` document, answered from its view.
fn mdzxRequest(
    handler: *Handler,
    arena: std.mem.Allocator,
    comptime method: []const u8,
    doc: *const mdzx.Doc,
    params: lsp.ParamsType(method),
    comptime for_doc: bool,
) lsp.ResultType(method) {
    const p = viewParams(doc, params) orelse return emptyResult(lsp.ResultType(method));
    const result = handler.sendRequestSync(arena, method, p) catch return emptyResult(lsp.ResultType(method));
    return mdzx.mapResult(arena, doc, params.textDocument.uri, result, for_doc) catch emptyResult(lsp.ResultType(method));
}

/// Like `mdzxRequest`, but a lookup that lands on a generated field binding
/// (`const name = self.name;`) continues to the field.
fn mdzxLookup(
    handler: *Handler,
    arena: std.mem.Allocator,
    comptime method: []const u8,
    doc: *const mdzx.Doc,
    params: lsp.ParamsType(method),
) lsp.ResultType(method) {
    const uri = params.textDocument.uri;
    var p = viewParams(doc, params) orelse return emptyResult(lsp.ResultType(method));
    var result = handler.sendRequestSync(arena, method, p) catch return emptyResult(lsp.ResultType(method));
    if (mdzx.firstDocRange(result, uri) == null and isEmpty(result)) {
        if (mdzx.fieldAccessAt(doc, p.position)) |field| {
            p.position = field;
            result = handler.sendRequestSync(arena, method, p) catch return emptyResult(lsp.ResultType(method));
        }
    }
    if (mdzx.firstDocRange(result, uri)) |range| {
        if (mdzx.bindingField(doc, range)) |field| {
            p.position = field;
            result = handler.sendRequestSync(arena, method, p) catch return emptyResult(lsp.ResultType(method));
        }
    }
    return mdzx.mapResult(arena, doc, uri, result, true) catch emptyResult(lsp.ResultType(method));
}

fn isEmpty(result: anytype) bool {
    return switch (@typeInfo(@TypeOf(result))) {
        .optional => result == null,
        else => false,
    };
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
    request: lsp.types.flat.InitializeParams,
) lsp.types.flat.InitializeResult {
    const client_encoding = choosePositionEncodingKind(request);
    handler.offset_encoding = toOffsetEncoding(client_encoding);
    handler.checker.encoding = handler.offset_encoding;

    var backing_request = request;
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

fn choosePositionEncodingKind(request: lsp.types.flat.InitializeParams) lsp.types.flat.PositionEncodingKind {
    if (request.capabilities.general) |general| {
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
    handler.sendNotificationSync(arena, "initialized", params);
}

pub fn shutdown(
    handler: *Handler,
    arena: std.mem.Allocator,
    _: void,
) ?void {
    return handler.sendRequestSync(arena, "shutdown", {}) catch null;
}

pub fn exit(
    handler: *Handler,
    arena: std.mem.Allocator,
    _: void,
) void {
    handler.sendNotificationSync(arena, "exit", {});
}

// -- Document sync --

pub fn @"textDocument/didOpen"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidOpenTextDocumentParams,
) !void {
    if (isZxUri(params.textDocument.uri)) {
        handler.storeAndDiagnose(params.textDocument.uri, params.textDocument.text);
        const zig_uri = handler.getZlsUri(params.textDocument.uri);

        handler.openZxImportsInBacking(arena, params.textDocument.uri, if (handler.mdzxDoc(params.textDocument.uri)) |d| d.view() else params.textDocument.text);

        handler.sendNotificationSync(arena, "textDocument/didOpen", .{
            .textDocument = .{
                .uri = zig_uri,
                .languageId = .{ .custom_value = "zig" },
                .version = params.textDocument.version,
                .text = try handler.backingText(arena, params.textDocument.uri, params.textDocument.text),
            },
        });
        return;
    }
    handler.sendNotificationSync(arena, "textDocument/didOpen", params);
}

pub fn @"textDocument/didChange"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidChangeTextDocumentParams,
) !void {
    if (isZxUri(params.textDocument.uri)) {
        const current_source = if (handler.zx_files.get(params.textDocument.uri)) |state|
            state.source
        else
            "";

        var full_text: []const u8 = current_source;
        var needs_free = false;
        defer if (needs_free) handler.allocator.free(full_text);

        for (params.contentChanges) |change| {
            switch (change) {
                .text_document_content_change_whole_document => |full| {
                    if (needs_free) handler.allocator.free(full_text);
                    full_text = full.text;
                    needs_free = false;
                },
                .text_document_content_change_partial => |inc| {
                    const new_text = text.applyIncrementalChange(
                        handler.allocator,
                        full_text,
                        inc.range,
                        inc.text,
                        handler.offset_encoding,
                    ) catch {
                        continue;
                    };
                    if (needs_free) handler.allocator.free(full_text);
                    full_text = new_text;
                    needs_free = true;
                },
            }
        }

        handler.storeAndDiagnose(params.textDocument.uri, full_text);
        handler.openZxImportsInBacking(arena, params.textDocument.uri, if (handler.mdzxDoc(params.textDocument.uri)) |d| d.view() else full_text);

        const zig_uri = handler.getZlsUri(params.textDocument.uri);
        handler.sendNotificationSync(arena, "textDocument/didChange", .{
            .textDocument = .{
                .uri = zig_uri,
                .version = params.textDocument.version,
            },
            .contentChanges = &.{.{ .text_document_content_change_whole_document = .{ .text = try handler.backingText(arena, params.textDocument.uri, full_text) } }},
        });
        return;
    }
    handler.sendNotificationSync(arena, "textDocument/didChange", params);
}

pub fn @"textDocument/didSave"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidSaveTextDocumentParams,
) !void {
    // Compile errors (route signatures, server handler registration, ...) need a build.
    if (uriToPath(params.textDocument.uri)) |path| handler.checker.request(path);
    if (isZxUri(params.textDocument.uri)) {
        handler.sendNotificationSync(arena, "textDocument/didSave", .{
            .textDocument = .{ .uri = handler.getZlsUri(params.textDocument.uri) },
            .text = if (mdzx.isMdzxUri(params.textDocument.uri)) null else params.text,
        });
        return;
    }
    handler.sendNotificationSync(arena, "textDocument/didSave", params);
}

pub fn @"textDocument/didClose"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidCloseTextDocumentParams,
) !void {
    if (isZxUri(params.textDocument.uri)) {
        handler.checker.close(params.textDocument.uri);

        if (handler.zx_files.fetchRemove(params.textDocument.uri)) |old| {
            const zig_uri = old.value.zig_uri;
            handler.sendNotificationSync(arena, "textDocument/didClose", .{
                .textDocument = .{ .uri = zig_uri },
            });
            handler.allocator.free(old.key);
            var state = old.value;
            state.deinit(handler.allocator);
            return;
        }
    }
    handler.sendNotificationSync(arena, "textDocument/didClose", params);
}

// -- Request handlers --

pub fn @"textDocument/hover"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.HoverParams,
) ?lsp.types.flat.Hover {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| {
        const offset = text.positionToOffset(doc.source, params.position, handler.offset_encoding);
        const view_offset = doc.toViewOffset(offset) orelse return null;
        if (html_hover.hover(arena, doc.view(), @intCast(view_offset)) catch null) |hover| {
            return .{
                .contents = .{ .markup_content = .{ .kind = .markdown, .value = hover.markdown } },
                .range = doc.sourceRangeOfView(hover.start_byte, hover.end_byte),
            };
        }
        var p = viewParams(&doc, params) orelse return null;
        var result = (handler.sendRequestSync(arena, "textDocument/hover", p) catch null) orelse blk: {
            p.position = mdzx.fieldAccessAt(&doc, p.position) orelse return null;
            var field = (handler.sendRequestSync(arena, "textDocument/hover", p) catch null) orelse return null;
            field.range = null;
            break :blk field;
        };
        if (result.range) |range| result.range = doc.sourceRangeOfView(
            text.positionToOffset(doc.view(), range.start, handler.offset_encoding),
            text.positionToOffset(doc.view(), range.end, handler.offset_encoding),
        );
        return result;
    }
    if (isZxUri(params.textDocument.uri)) {
        if (handler.propHover(arena, params)) |hover| return hover;
        if (handler.htmlHover(arena, params)) |hover| return hover;
        if (handler.inZxMarkup(arena, params.textDocument.uri, params.position)) return null;
    }

    const mapped = handler.remapUri(lsp.types.flat.HoverParams, params);
    return handler.sendRequestSync(arena, "textDocument/hover", mapped) catch null;
}

/// A `.zx` position in markup outside `{...}`: no Zig there for ZLS to answer about.
fn inZxMarkup(handler: *Handler, arena: std.mem.Allocator, uri: []const u8, position: lsp.types.flat.Position) bool {
    if (!isZxUri(uri) or mdzx.isMdzxUri(uri)) return false;
    const state = handler.zx_files.get(uri) orelse return false;
    const offset = text.positionToOffset(state.source, position, handler.offset_encoding);
    return text.inMarkup(arena, state.source, offset);
}

fn propHover(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.HoverParams,
) ?lsp.types.flat.Hover {
    const state = handler.zx_files.get(params.textDocument.uri) orelse return null;
    const offset = text.positionToOffset(state.source, params.position, handler.offset_encoding);
    var r = handler.propsResolver(arena, params.textDocument.uri, state.source) orelse return null;
    const at = props.propAt(arena, &r, state.source, @intCast(offset)) orelse return null;
    return .{
        .contents = .{ .markup_content = .{
            .kind = .markdown,
            .value = at.component.fieldMarkdown(arena, at.field) catch return null,
        } },
        .range = .{
            .start = text.offsetToPosition(state.source, at.start, handler.offset_encoding),
            .end = text.offsetToPosition(state.source, at.end, handler.offset_encoding),
        },
    };
}

fn htmlHover(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.HoverParams,
) ?lsp.types.flat.Hover {
    const state = handler.zx_files.get(params.textDocument.uri) orelse return null;
    const offset = text.positionToOffset(state.source, params.position, handler.offset_encoding);

    const result = html_hover.hover(arena, state.source, @intCast(offset)) catch return null;
    const hover = result orelse return null;

    return .{
        .contents = .{
            .markup_content = .{
                .kind = .markdown,
                .value = hover.markdown,
            },
        },
        .range = .{
            .start = text.offsetToPosition(state.source, hover.start_byte, handler.offset_encoding),
            .end = text.offsetToPosition(state.source, hover.end_byte, handler.offset_encoding),
        },
    };
}

pub fn @"textDocument/completion"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.CompletionParams,
) error{OutOfMemory}!lsp.ResultType("textDocument/completion") {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| {
        const uri = params.textDocument.uri;
        const offset = text.positionToOffset(doc.source, params.position, handler.offset_encoding);
        const view_offset = doc.toViewOffset(offset) orelse return null;
        if (html_complete.complete(arena, doc.view(), @intCast(view_offset)) catch null) |html_result| {
            var result = html_result;
            mdzx.mapCompletion(&doc, uri, &result);
            return result;
        }
        const p = viewParams(&doc, params) orelse return null;
        var result = handler.sendRequestSync(arena, "textDocument/completion", p) catch null;
        mdzx.mapCompletion(&doc, uri, &result);
        return result;
    }
    if (isZxUri(params.textDocument.uri)) {
        if (handler.htmlComplete(arena, params)) |result| return result;
        if (handler.inZxMarkup(arena, params.textDocument.uri, params.position)) return null;
    }

    const mapped = handler.remapUri(lsp.types.flat.CompletionParams, params);
    return handler.sendRequestSync(arena, "textDocument/completion", mapped) catch null;
}

fn htmlComplete(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.CompletionParams,
) ?lsp.types.completion.Result {
    const state = handler.zx_files.get(params.textDocument.uri) orelse return null;
    const offset = text.positionToOffset(state.source, params.position, handler.offset_encoding);
    var r = handler.propsResolver(arena, params.textDocument.uri, state.source);
    return html_complete.completeWith(arena, state.source, @intCast(offset), if (r) |*x| x else null) catch null;
}

pub fn @"textDocument/signatureHelp"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.SignatureHelpParams,
) error{OutOfMemory}!?lsp.types.flat.SignatureHelp {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| return handler.mdzxRequest(arena, "textDocument/signatureHelp", &doc, params, false);
    if (handler.inZxMarkup(arena, params.textDocument.uri, params.position)) return null;
    const mapped = handler.remapUri(lsp.types.flat.SignatureHelpParams, params);
    return handler.sendRequestSync(arena, "textDocument/signatureHelp", mapped) catch null;
}

pub fn @"textDocument/definition"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DefinitionParams,
) error{OutOfMemory}!lsp.ResultType("textDocument/definition") {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| return handler.mdzxLookup(arena, "textDocument/definition", &doc, params);
    if (handler.inZxMarkup(arena, params.textDocument.uri, params.position)) return null;
    const mapped = handler.remapUri(lsp.types.flat.DefinitionParams, params);
    const result = handler.sendRequestSync(arena, "textDocument/definition", mapped) catch null;
    return handler.remapResponseUris(result);
}

pub fn @"textDocument/typeDefinition"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.TypeDefinitionParams,
) error{OutOfMemory}!lsp.ResultType("textDocument/typeDefinition") {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| return handler.mdzxLookup(arena, "textDocument/typeDefinition", &doc, params);
    if (handler.inZxMarkup(arena, params.textDocument.uri, params.position)) return null;
    const mapped = handler.remapUri(lsp.types.flat.TypeDefinitionParams, params);
    const result = handler.sendRequestSync(arena, "textDocument/typeDefinition", mapped) catch null;
    return handler.remapResponseUris(result);
}

pub fn @"textDocument/implementation"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.ImplementationParams,
) error{OutOfMemory}!lsp.ResultType("textDocument/implementation") {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| return handler.mdzxRequest(arena, "textDocument/implementation", &doc, params, true);
    if (handler.inZxMarkup(arena, params.textDocument.uri, params.position)) return null;
    const mapped = handler.remapUri(lsp.types.flat.ImplementationParams, params);
    const result = handler.sendRequestSync(arena, "textDocument/implementation", mapped) catch null;
    return handler.remapResponseUris(result);
}

pub fn @"textDocument/declaration"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DeclarationParams,
) error{OutOfMemory}!lsp.ResultType("textDocument/declaration") {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| return handler.mdzxLookup(arena, "textDocument/declaration", &doc, params);
    if (handler.inZxMarkup(arena, params.textDocument.uri, params.position)) return null;
    const mapped = handler.remapUri(lsp.types.flat.DeclarationParams, params);
    const result = handler.sendRequestSync(arena, "textDocument/declaration", mapped) catch null;
    return handler.remapResponseUris(result);
}

pub fn @"textDocument/prepareRename"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.PrepareRenameParams,
) ?lsp.types.flat.PrepareRenameResult {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| return handler.mdzxRequest(arena, "textDocument/prepareRename", &doc, params, false);
    if (handler.inZxMarkup(arena, params.textDocument.uri, params.position)) return null;
    const mapped = handler.remapUri(lsp.types.flat.PrepareRenameParams, params);
    return handler.sendRequestSync(arena, "textDocument/prepareRename", mapped) catch null;
}

pub fn @"textDocument/rename"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.RenameParams,
) error{OutOfMemory}!?lsp.types.flat.WorkspaceEdit {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| return handler.mdzxRequest(arena, "textDocument/rename", &doc, params, true);
    if (handler.inZxMarkup(arena, params.textDocument.uri, params.position)) return null;
    const mapped = handler.remapUri(lsp.types.flat.RenameParams, params);
    const result = handler.sendRequestSync(arena, "textDocument/rename", mapped) catch null;
    return handler.remapResponseUris(result);
}

pub fn @"textDocument/references"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.ReferenceParams,
) error{OutOfMemory}!?[]const lsp.types.flat.Location {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| return handler.mdzxRequest(arena, "textDocument/references", &doc, params, true);
    if (handler.inZxMarkup(arena, params.textDocument.uri, params.position)) return null;
    const mapped = handler.remapUri(lsp.types.flat.ReferenceParams, params);
    const result = handler.sendRequestSync(arena, "textDocument/references", mapped) catch null;
    return handler.remapResponseUris(result);
}

pub fn @"textDocument/documentHighlight"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DocumentHighlightParams,
) error{OutOfMemory}!?[]const lsp.types.flat.DocumentHighlight {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| return handler.mdzxRequest(arena, "textDocument/documentHighlight", &doc, params, false);
    if (handler.inZxMarkup(arena, params.textDocument.uri, params.position)) return null;
    const mapped = handler.remapUri(lsp.types.flat.DocumentHighlightParams, params);
    return handler.sendRequestSync(arena, "textDocument/documentHighlight", mapped) catch null;
}

pub fn @"textDocument/willSaveWaitUntil"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.WillSaveTextDocumentParams,
) error{OutOfMemory}!?[]const lsp.types.flat.TextEdit {
    if (mdzx.isMdzxUri(params.textDocument.uri)) return null;
    return handler.sendRequestSync(arena, "textDocument/willSaveWaitUntil", params) catch null;
}

pub fn @"textDocument/semanticTokens/full"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.SemanticTokensParams,
) error{OutOfMemory}!?lsp.types.flat.SemanticTokens {
    if (isZxUri(params.textDocument.uri)) {
        var new_params = params;
        new_params.textDocument = .{ .uri = handler.getZlsUri(params.textDocument.uri) };
        const from_zls = handler.sendRequestSync(arena, "textDocument/semanticTokens/full", new_params) catch null;
        // ZLS skips markup; add the Zig inside it (`{for ... |c| (`, `onclick={...}`).
        const state = handler.zx_files.get(params.textDocument.uri) orelse return from_zls;
        const zls_data: []const u32 = if (from_zls) |t| t.data else &.{};
        if (mdzx.isMdzxUri(params.textDocument.uri)) {
            const doc = handler.mdzxDoc(params.textDocument.uri) orelse return null;
            const merged = markup_tokens.merge(arena, doc.view(), zls_data, handler.offset_encoding) catch return null;
            return .{ .resultId = null, .data = try mdzx.remapTokens(arena, &doc, merged) };
        }
        const data = markup_tokens.merge(arena, state.source, zls_data, handler.offset_encoding) catch return from_zls;
        return .{ .resultId = if (from_zls) |t| t.resultId else null, .data = data };
    }
    return handler.sendRequestSync(arena, "textDocument/semanticTokens/full", params) catch null;
}

pub fn @"textDocument/semanticTokens/range"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.SemanticTokensRangeParams,
) error{OutOfMemory}!?lsp.types.flat.SemanticTokens {
    if (mdzx.isMdzxUri(params.textDocument.uri)) return null;
    return handler.sendRequestSync(arena, "textDocument/semanticTokens/range", params) catch null;
}

pub fn @"textDocument/inlayHint"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.InlayHintParams,
) error{OutOfMemory}!?[]const lsp.types.flat.InlayHint {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| {
        var p = params;
        p.range = .{ .start = .{ .line = 0, .character = 0 }, .end = text.offsetToPosition(doc.view(), doc.view().len, handler.offset_encoding) };
        const hints = (handler.sendRequestSync(arena, "textDocument/inlayHint", p) catch null) orelse return null;
        const state = handler.zx_files.get(params.textDocument.uri) orelse return null;
        const outside_markup = try filterInlayHintsForZxBlocks(arena, hints, &.{ .zig_uri = "", .source = doc.view(), .zx_block_ranges = state.zx_block_ranges }, handler.offset_encoding);
        return try mdzx.keepMapped(arena, &doc, params.textDocument.uri, lsp.types.flat.InlayHint, outside_markup, false);
    }
    if (isZxUri(params.textDocument.uri)) {
        var new_params = params;
        new_params.textDocument = .{ .uri = handler.getZlsUri(params.textDocument.uri) };
        const hints = handler.sendRequestSync(arena, "textDocument/inlayHint", new_params) catch null;
        if (hints) |backing_hints| {
            if (handler.zx_files.get(params.textDocument.uri)) |state| {
                return try filterInlayHintsForZxBlocks(arena, backing_hints, &state, handler.offset_encoding);
            }
        }
        return hints;
    }
    return handler.sendRequestSync(arena, "textDocument/inlayHint", params) catch null;
}

pub fn @"textDocument/documentSymbol"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DocumentSymbolParams,
) error{OutOfMemory}!lsp.ResultType("textDocument/documentSymbol") {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| {
        const result = handler.sendRequestSync(arena, "textDocument/documentSymbol", params) catch return null;
        return mdzx.mapResult(arena, &doc, params.textDocument.uri, result, false) catch null;
    }
    if (mdzx.isMdzxUri(params.textDocument.uri)) return null;
    if (isZxUri(params.textDocument.uri)) {
        var new_params = params;
        new_params.textDocument = .{ .uri = handler.getZlsUri(params.textDocument.uri) };
        return handler.sendRequestSync(arena, "textDocument/documentSymbol", new_params) catch null;
    }
    return handler.sendRequestSync(arena, "textDocument/documentSymbol", params) catch null;
}

pub fn @"textDocument/formatting"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DocumentFormattingParams,
) error{OutOfMemory}!?[]const lsp.types.flat.TextEdit {
    if (mdzx.isMdzxUri(params.textDocument.uri)) return handler.formatMdzx(arena, params.textDocument.uri);
    if (isZxUri(params.textDocument.uri)) {
        if (handler.zx_files.get(params.textDocument.uri)) |state| {
            const source_z = try handler.allocator.dupeSentinel(u8, state.source, 0);
            defer handler.allocator.free(source_z);

            var format_result = lang.Ast.fmt(handler.allocator, source_z) catch |err| {
                std.log.err("lang.Ast.fmt failed for {s}: {s}", .{ params.textDocument.uri, @errorName(err) });
                return null;
            };
            defer format_result.deinit(handler.allocator);

            const formatted = format_result.source orelse return null;
            if (std.mem.eql(u8, formatted, state.source)) {
                return null;
            }

            const end = text.offsetToPosition(state.source, state.source.len, handler.offset_encoding);
            const edits = try arena.alloc(lsp.types.flat.TextEdit, 1);
            edits[0] = .{
                .range = .{
                    .start = .{ .line = 0, .character = 0 },
                    .end = end,
                },
                .newText = try arena.dupe(u8, formatted),
            };
            return edits;
        }
    }
    return handler.sendRequestSync(arena, "textDocument/formatting", params) catch null;
}

/// Formats the frontmatter; the markdown body is left as written.
fn formatMdzx(handler: *Handler, arena: std.mem.Allocator, uri: []const u8) error{OutOfMemory}!?[]const lsp.types.flat.TextEdit {
    const state = handler.zx_files.get(uri) orelse return null;
    const fm = mdzx.frontmatterContent(state.source) orelse return null;
    const content = state.source[fm.start..fm.end];
    const content_z = try handler.allocator.dupeSentinel(u8, content, 0);
    defer handler.allocator.free(content_z);

    var result = lang.Ast.fmt(handler.allocator, content_z) catch return null;
    defer result.deinit(handler.allocator);
    const formatted = result.source orelse return null;
    if (std.mem.eql(u8, formatted, content)) return null;

    const edits = try arena.alloc(lsp.types.flat.TextEdit, 1);
    edits[0] = .{
        .range = .{
            .start = text.offsetToPosition(state.source, fm.start, handler.offset_encoding),
            .end = text.offsetToPosition(state.source, fm.end, handler.offset_encoding),
        },
        .newText = try arena.dupe(u8, formatted),
    };
    return edits;
}

pub fn @"textDocument/codeAction"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.CodeActionParams,
) error{OutOfMemory}!lsp.ResultType("textDocument/codeAction") {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| {
        const uri = params.textDocument.uri;
        var p = params;
        var to_view: mdzx.Mapper = .{ .doc = &doc, .uri = uri, .dir = .to_view };
        to_view.all(&p.range);
        if (to_view.failed) return null;
        var diags = std.ArrayList(lsp.types.flat.Diagnostic).empty;
        for (params.context.diagnostics) |d| {
            var copy = d;
            var m: mdzx.Mapper = .{ .doc = &doc, .uri = uri, .dir = .to_view };
            m.all(&copy.range);
            if (!m.failed) try diags.append(arena, copy);
        }
        p.context.diagnostics = diags.items;
        const result = handler.sendRequestSync(arena, "textDocument/codeAction", p) catch return null;
        return mdzx.mapResult(arena, &doc, uri, result, true) catch null;
    }
    if (mdzx.isMdzxUri(params.textDocument.uri)) return null;
    if (isZxUri(params.textDocument.uri)) {
        var new_params = params;
        new_params.textDocument = .{ .uri = handler.getZlsUri(params.textDocument.uri) };
        return handler.sendRequestSync(arena, "textDocument/codeAction", new_params) catch null;
    }
    return handler.sendRequestSync(arena, "textDocument/codeAction", params) catch null;
}

pub fn @"textDocument/foldingRange"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.FoldingRangeParams,
) error{OutOfMemory}!?[]const lsp.types.flat.FoldingRange {
    if (handler.mdzxDoc(params.textDocument.uri)) |doc| {
        const ranges = (handler.sendRequestSync(arena, "textDocument/foldingRange", params) catch null) orelse return null;
        var out = std.ArrayList(lsp.types.flat.FoldingRange).empty;
        for (ranges) |fold| {
            const start = viewLineToSource(&doc, fold.startLine) orelse continue;
            const end = viewLineToSource(&doc, fold.endLine) orelse continue;
            if (end <= start) continue;
            var copy = fold;
            copy.startLine = start;
            copy.endLine = end;
            copy.startCharacter = null;
            copy.endCharacter = null;
            try out.append(arena, copy);
        }
        return out.items;
    }
    if (mdzx.isMdzxUri(params.textDocument.uri)) return null;
    if (isZxUri(params.textDocument.uri)) {
        var new_params = params;
        new_params.textDocument = .{ .uri = handler.getZlsUri(params.textDocument.uri) };
        return handler.sendRequestSync(arena, "textDocument/foldingRange", new_params) catch null;
    }
    return handler.sendRequestSync(arena, "textDocument/foldingRange", params) catch null;
}

/// Source line of a view line, through its first non-blank byte.
fn viewLineToSource(doc: *const mdzx.Doc, line: u32) ?u32 {
    const view = doc.view();
    var off = mdzx.lineColToOffset(view, line, 0);
    while (off < view.len and (view[off] == ' ' or view[off] == '\t')) off += 1;
    const src = doc.mapped.toSrc(off) orelse return null;
    return mdzx.offsetToLineCol(doc.source, src).line;
}

pub fn @"textDocument/selectionRange"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.SelectionRangeParams,
) error{OutOfMemory}!?[]const lsp.types.flat.SelectionRange {
    if (mdzx.isMdzxUri(params.textDocument.uri)) return null;
    return handler.sendRequestSync(arena, "textDocument/selectionRange", params) catch null;
}

pub fn @"workspace/didChangeWatchedFiles"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidChangeWatchedFilesParams,
) !void {
    handler.sendNotificationSync(arena, "workspace/didChangeWatchedFiles", params);
}

pub fn @"workspace/didChangeWorkspaceFolders"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidChangeWorkspaceFoldersParams,
) !void {
    handler.sendNotificationSync(arena, "workspace/didChangeWorkspaceFolders", params);
}

pub fn @"workspace/didChangeConfiguration"(
    handler: *Handler,
    arena: std.mem.Allocator,
    params: lsp.types.flat.DidChangeConfigurationParams,
) !void {
    handler.sendNotificationSync(arena, "workspace/didChangeConfiguration", params);
}

pub fn onResponse(
    handler: *Handler,
    arena: std.mem.Allocator,
    response: lsp.JsonRPCMessage.Response,
) void {
    handler.vtable.onResponse(handler.ptr, arena, response);
}
