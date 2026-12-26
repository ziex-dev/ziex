const std = @import("std");
const zx = @import("../../../../root.zig");

const Route = zx.Route;
const Request = zx.http.Request;
const Response = zx.http.Response;
const Status = zx.http.Status;
const ContentType = zx.http.ContentType;
const RequestError = zx.http.RequestError;

pub const Options = struct {
    request: struct {
        body: ?type = null,
        query: ?type = null,
    } = .{},
    /// One type, sent as `200`, or a `union(enum)` with a `zx.http.Status` name per response.
    response: ?type = null,
};

/// How `schema.request.body` parses the body.
pub const Format = union(enum) {
    json: std.json.ParseOptions,
};

/// Types a route's request and response; goes in any slot after `route`, or replaces it:
///
/// ```zig
/// pub fn POST(route: zx.Route, schema: zx.Route.Schema(.{
///     .request = .{ .body = NewUser },
///     .response = union(enum) { created: User, not_found: Error },
/// })) !void {
///     const new_user = try schema.request.body(.{ .json = .{} });
///     try schema.response.json(User{ .name = new_user.name }, .{}); // 201
/// }
/// ```
pub fn Schema(comptime schema_options: Options) type {
    if (schema_options.request.query) |Q| {
        if (@typeInfo(Q) != .@"struct") @compileError("Route.Schema: `.request.query` must be a struct, got `" ++ @typeName(Q) ++ "`");
    }
    if (schema_options.response) |R| checkResponses(R);

    return struct {
        const Self = @This();

        pub const options: Options = schema_options;

        route: Route,
        request: TypedRequest,
        response: TypedResponse,

        pub fn init(route: Route) Self {
            return .{
                .route = route,
                .request = .{ .inner = route.request },
                .response = .{ .inner = route.response },
            };
        }

        pub const TypedRequest = struct {
            inner: Request,

            const Body = options.request.body orelse void;
            const Query = options.request.query orelse void;

            pub fn body(self: TypedRequest, format: Format) (RequestError || error{OutOfMemory})!Body {
                if (options.request.body == null) @compileError("the schema declares no `.request.body`");
                // Body first: a request without one needs no `Content-Type`.
                const raw = self.inner.text() orelse return error.MissingBody;
                const content_type = self.inner.headers.get("content-type") orelse "";
                if (ContentType.essence(content_type).len == 0) return error.MissingContentType;
                switch (format) {
                    .json => |parse_options| {
                        if (!ContentType.isJson(content_type)) return error.UnsupportedMediaType;
                        return std.json.parseFromSliceLeaky(Body, self.inner.arena, raw, parse_options) catch |err| switch (err) {
                            error.OutOfMemory => error.OutOfMemory,
                            else => {
                                std.log.debug("invalid request body: {t}", .{err});
                                return switch (err) {
                                    error.SyntaxError, error.UnexpectedEndOfInput, error.BufferUnderrun => error.MalformedBody,
                                    else => error.InvalidBody,
                                };
                            },
                        };
                    },
                }
            }

            /// A missing parameter takes the field's default, else null when optional.
            pub fn query(self: TypedRequest) RequestError!Query {
                if (options.request.query == null) @compileError("the schema declares no `.request.query`");
                const info = @typeInfo(Query).@"struct";
                var result: Query = undefined;
                inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
                    const optional = @typeInfo(F) == .optional;
                    const V = if (optional) @typeInfo(F).optional.child else F;
                    const default: ?F = comptime attrs.defaultValue(F) orelse if (optional) @as(F, null) else null;
                    @field(result, name) = if (self.inner.query.get(name)) |raw|
                        zx.http.parseValue(V, raw) orelse return error.InvalidQueryParam
                    else
                        default orelse return error.MissingQueryParam;
                }
                return result;
            }
        };

        pub const TypedResponse = struct {
            inner: Response,

            /// The value's type picks the status; for a shared type, name it: `Responses{ .conflict = err }`.
            pub fn json(self: TypedResponse, value: anytype, stringify_options: std.json.Stringify.Options) !void {
                const R = options.response orelse @compileError("the schema declares no `.response`");
                if (comptime !isResponses(R)) {
                    try self.send(.ok, @as(R, value), stringify_options);
                } else if (@TypeOf(value) == R) {
                    switch (value) {
                        inline else => |payload, tag| try self.send(@field(Status, @tagName(tag)), payload, stringify_options),
                    }
                } else {
                    try self.send(comptime statusOf(R, @TypeOf(value)), value, stringify_options);
                }
            }

            fn send(self: TypedResponse, status: Status, payload: anytype, stringify_options: std.json.Stringify.Options) !void {
                self.inner.setStatus(status);
                if (@TypeOf(payload) != void) try self.inner.json(payload, stringify_options);
            }
        };
    };
}

pub fn isSchema(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "options") and @TypeOf(T.options) == Options;
}

fn isResponses(comptime R: type) bool {
    return @typeInfo(R) == .@"union";
}

fn checkResponses(comptime R: type) void {
    if (!isResponses(R)) return;
    const info = @typeInfo(R).@"union";
    if (info.tag_type == null) @compileError("Route.Schema: `.response` must be a `union(enum)`, got an untagged union");
    for (info.field_names, info.field_types) |name, F| {
        if (!@hasField(Status, name)) @compileError("Route.Schema: response `" ++ name ++ "` is not a `" ++ @typeName(Status) ++ "` name, e.g. `ok` or `not_found`");
        const status = @field(Status, name);
        if (status.class() == .informational) @compileError("Route.Schema: `" ++ name ++ "` can't be a final response");
        const bodyless = status == .no_content or status == .reset_content or status == .not_modified;
        if (bodyless and F != void) @compileError("Route.Schema: `" ++ name ++ "` can't have a body; make it `void`");
    }
}

fn statusOf(comptime R: type, comptime T: type) Status {
    var status: ?Status = null;
    const info = @typeInfo(R).@"union";
    for (info.field_names, info.field_types) |name, F| {
        if (F != T) continue;
        if (status != null) @compileError("more than one response is a `" ++ @typeName(T) ++ "`; name the status: `json(Responses{ ." ++ name ++ " = ... }, .{})`");
        status = @field(Status, name);
    }
    return status orelse @compileError("`" ++ @typeName(T) ++ "` is not a declared response type; name the status: `json(Responses{ .<status> = ... }, .{})`");
}
