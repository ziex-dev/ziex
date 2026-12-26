const std = @import("std");
const Writer = std.Io.Writer;

pub const Unit = enum {
    percent,
    px,
    em,
    rem,
    ex,
    rex,
    cap,
    rcap,
    ch,
    rch,
    ic,
    ric,
    lh,
    rlh,
    vw,
    vh,
    vi,
    vb,
    vmin,
    vmax,
    svw,
    svh,
    lvw,
    lvh,
    dvw,
    dvh,
    cqw,
    cqh,
    cqi,
    cqb,
    cqmin,
    cqmax,
    cm,
    mm,
    q,
    in,
    pt,
    pc,
    deg,
    grad,
    rad,
    turn,
    s,
    ms,
    hz,
    khz,
    dpi,
    dpcm,
    dppx,
    fr,

    pub fn toString(self: Unit) []const u8 {
        return if (self == .percent) "%" else @tagName(self);
    }
};

pub const Dimension = struct {
    value: f32,
    unit: Unit,

    pub fn format(self: Dimension, w: *Writer) Writer.Error!void {
        try w.print("{d}{s}", .{ self.value, self.unit.toString() });
    }
};

pub const Sides = struct {
    values: [4]f32,
    unit: Unit,

    pub fn format(self: Sides, w: *Writer) Writer.Error!void {
        const v = self.values;
        const count: usize = if (v[0] == v[2] and v[1] == v[3]) 2 else 4;
        for (v[0..count], 0..) |value, i| {
            if (i > 0) try w.writeByte(' ');
            try w.print("{d}{s}", .{ value, self.unit.toString() });
        }
    }
};

pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: f32,

    pub fn format(self: Rgba, w: *Writer) Writer.Error!void {
        try w.print("rgba({d}, {d}, {d}, {d})", .{ self.r, self.g, self.b, self.a });
    }
};

// A sum of lengths, such as `100% - 48px`. Same units are added up.
pub const Calc = struct {
    const units = [_]Unit{ .percent, .px, .rem, .em, .vw, .vh };

    terms: [units.len]f32 = @splat(0),

    pub fn percent(value: f32) Calc {
        return term(.percent, value);
    }

    pub fn px(value: f32) Calc {
        return term(.px, value);
    }

    pub fn rem(value: f32) Calc {
        return term(.rem, value);
    }

    pub fn em(value: f32) Calc {
        return term(.em, value);
    }

    pub fn vw(value: f32) Calc {
        return term(.vw, value);
    }

    pub fn vh(value: f32) Calc {
        return term(.vh, value);
    }

    pub fn add(self: Calc, other: Calc) Calc {
        var out = self;
        for (&out.terms, other.terms) |*a, b| a.* += b;
        return out;
    }

    pub fn sub(self: Calc, other: Calc) Calc {
        return self.add(other.mul(-1));
    }

    pub fn mul(self: Calc, factor: f32) Calc {
        var out = self;
        for (&out.terms) |*value| value.* *= factor;
        return out;
    }

    pub fn div(self: Calc, factor: f32) Calc {
        return self.mul(1 / factor);
    }

    pub fn format(self: Calc, w: *Writer) Writer.Error!void {
        try w.writeAll("calc(");
        var first = true;
        for (self.terms, units) |value, unit| {
            if (value == 0) continue;
            if (!first) try w.writeAll(if (value < 0) " - " else " + ");
            const shown: Dimension = .{ .value = if (first) value else @abs(value), .unit = unit };
            try shown.format(w);
            first = false;
        }
        try w.writeAll(if (first) "0px)" else ")");
    }

    fn term(comptime unit: Unit, value: f32) Calc {
        var out: Calc = .{};
        out.terms[comptime std.mem.findScalar(Unit, &units, unit).?] = value;
        return out;
    }
};

// Any CSS value.
pub const Value = union(enum) {
    raw: []const u8,
    variable: []const u8,
    dimension: Dimension,
    sides: Sides,
    number: f32,
    hex: u32,
    rgba: Rgba,
    calc: Calc,
    items: Items,

    pub fn format(self: Value, w: *Writer) Writer.Error!void {
        switch (self) {
            .raw => |text| try w.writeAll(text),
            .variable => |name| try w.print("var(--{s})", .{name}),
            .number => |number| try w.print("{d}", .{number}),
            .hex => |hex| try w.print("#{x:0>6}", .{hex}),
            inline else => |payload| try payload.format(w),
        }
    }
};

// Values of one property's type, which is erased as `Value` can't depend on it.
pub const Items = struct {
    ptr: *const anyopaque,
    len: u32,
    separator: enum(u8) { space = ' ', comma = ',' },
    at: *const fn (ptr: *const anyopaque, i: usize) *const Value,

    fn init(comptime T: type, values: []const T, separator: @FieldType(Items, "separator")) Items {
        const Element = struct {
            fn at(ptr: *const anyopaque, i: usize) *const Value {
                const items: [*]const T = @ptrCast(@alignCast(ptr));
                return &items[i].value;
            }
        };
        return .{ .ptr = values.ptr, .len = @intCast(values.len), .separator = separator, .at = &Element.at };
    }

    pub fn format(self: Items, w: *Writer) Writer.Error!void {
        for (0..self.len) |i| {
            if (i > 0) try w.writeAll(if (self.separator == .comma) ", " else " ");
            try self.at(self.ptr, i).format(w);
        }
    }
};

// The constructors of a property's type `T`, which wraps a `Value`. A property only exposes
// those its grammar allows.
pub fn Constructors(comptime T: type) type {
    return struct {
        pub fn raw(text: []const u8) T {
            return .{ .value = .{ .raw = text } };
        }

        pub fn variable(name: []const u8) T {
            return .{ .value = .{ .variable = name } };
        }

        pub fn join(values: []const T) T {
            return .{ .value = .{ .items = .init(T, values, .space) } };
        }

        pub fn list(values: []const T) T {
            return .{ .value = .{ .items = .init(T, values, .comma) } };
        }

        pub fn unit(value: f32, u: Unit) T {
            return .{ .value = .{ .dimension = .{ .value = value, .unit = u } } };
        }

        pub fn number(value: f32) T {
            return .{ .value = .{ .number = value } };
        }

        pub fn px(value: f32) T {
            return unit(value, .px);
        }

        pub fn px2(y: f32, x: f32) T {
            return px4(y, x, y, x);
        }

        pub fn px4(top: f32, right: f32, bottom: f32, left: f32) T {
            return .{ .value = .{ .sides = .{ .values = .{ top, right, bottom, left }, .unit = .px } } };
        }

        pub fn em(value: f32) T {
            return unit(value, .em);
        }

        pub fn em2(y: f32, x: f32) T {
            return .{ .value = .{ .sides = .{ .values = .{ y, x, y, x }, .unit = .em } } };
        }

        pub fn rem(value: f32) T {
            return unit(value, .rem);
        }

        pub fn rem2(y: f32, x: f32) T {
            return .{ .value = .{ .sides = .{ .values = .{ y, x, y, x }, .unit = .rem } } };
        }

        pub fn vh(value: f32) T {
            return unit(value, .vh);
        }

        pub fn vw(value: f32) T {
            return unit(value, .vw);
        }

        pub fn dvh(value: f32) T {
            return unit(value, .dvh);
        }

        pub fn vmin(value: f32) T {
            return unit(value, .vmin);
        }

        pub fn vmax(value: f32) T {
            return unit(value, .vmax);
        }

        pub fn percent(value: f32) T {
            return unit(value, .percent);
        }

        pub fn percent2(y: f32, x: f32) T {
            return .{ .value = .{ .sides = .{ .values = .{ y, x, y, x }, .unit = .percent } } };
        }

        pub fn calc(value: Calc) T {
            return .{ .value = .{ .calc = value } };
        }

        pub fn hex(value: u32) T {
            return .{ .value = .{ .hex = value } };
        }

        pub fn rgb(r: u8, g: u8, b: u8) T {
            return rgba(r, g, b, 1);
        }

        pub fn rgba(r: u8, g: u8, b: u8, a: f32) T {
            return .{ .value = .{ .rgba = .{ .r = r, .g = g, .b = b, .a = a } } };
        }

        pub fn deg(value: f32) T {
            return unit(value, .deg);
        }

        pub fn turn(value: f32) T {
            return unit(value, .turn);
        }

        pub fn s(value: f32) T {
            return unit(value, .s);
        }

        pub fn ms(value: f32) T {
            return unit(value, .ms);
        }

        pub fn fr(value: f32) T {
            return unit(value, .fr);
        }
    };
}

// A custom property's value, which can be anything.
pub const Any = struct {
    value: Value,

    const C = Constructors(Any);
    pub const raw = C.raw;
    pub const variable = C.variable;
    pub const join = C.join;
    pub const list = C.list;
    pub const unit = C.unit;
    pub const number = C.number;
    pub const px = C.px;
    pub const em = C.em;
    pub const rem = C.rem;
    pub const percent = C.percent;
    pub const calc = C.calc;
    pub const hex = C.hex;
    pub const rgb = C.rgb;
    pub const rgba = C.rgba;
    pub const deg = C.deg;
    pub const s = C.s;
    pub const ms = C.ms;

    pub fn format(self: Any, w: *Writer) Writer.Error!void {
        return self.value.format(w);
    }
};

// A custom property, named without its leading dashes.
pub const Variable = struct { []const u8, Any };

// Writes declarations first, then nested rules, as CSS nesting needs. `selectors` maps
// the fields of `style` that hold a nested style to what they select. `style` is a pointer,
// as a style is too large to copy.
pub fn formatStyle(style: anytype, comptime selectors: anytype, w: *Writer) Writer.Error!void {
    try formatDeclarations(style, selectors, w);
    try formatSelected(style, selectors, '&', w);
    for (style.nest) |rule| try formatNested(rule[0], &rule[1], w);
    // Breakpoints last, so they win over every rule above.
    try formatSelected(style, selectors, '@', w);
}

pub fn formatDeclarations(style: anytype, comptime selectors: anytype, w: *Writer) Writer.Error!void {
    @setEvalBranchQuota(500_000);
    for (style.vars) |variable| {
        try w.print("--{s}: ", .{variable[0]});
        try variable[1].format(w);
        try w.writeAll("; ");
    }
    inline for (@typeInfo(@TypeOf(style.*)).@"struct".field_names) |name| {
        if (comptime isReserved(name) or @hasField(@TypeOf(selectors), name)) continue;
        if (@field(style, name)) |*value| try formatDeclaration(comptime cssName(name), &value.value, w);
    }
    if (style.extra) |text| try w.writeAll(text);
}

fn formatSelected(style: anytype, comptime selectors: anytype, comptime start: u8, w: *Writer) Writer.Error!void {
    @setEvalBranchQuota(20_000);
    inline for (@typeInfo(@TypeOf(selectors)).@"struct".field_names) |name| {
        const selector = @field(selectors, name);
        if (selector[0] != start) continue;
        if (@field(style, name)) |nested| try formatNested(selector, nested, w);
    }
}

// Writes the declaration of a `Prop`, a union with a tag for each property.
pub fn formatProp(prop: anytype, w: *Writer) Writer.Error!void {
    @setEvalBranchQuota(500_000);
    switch (prop.*) {
        inline else => |*value, tag| try formatDeclaration(comptime cssName(@tagName(tag)), &value.value, w),
    }
}

noinline fn formatDeclaration(name: []const u8, value: *const Value, w: *Writer) Writer.Error!void {
    try w.writeAll(name);
    try w.writeAll(": ");
    try value.format(w);
    try w.writeAll("; ");
}

fn formatNested(selector: []const u8, style: anytype, w: *Writer) Writer.Error!void {
    try w.print("{s} {{ ", .{selector});
    try style.format(w);
    try w.writeAll("} ");
}

fn isReserved(name: []const u8) bool {
    for ([_][]const u8{ "vars", "extra", "nest" }) |reserved| {
        if (std.mem.eql(u8, name, reserved)) return true;
    }
    return false;
}

fn cssName(comptime name: []const u8) []const u8 {
    comptime {
        var buffer: [name.len + 1]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        formatName(name, &w) catch unreachable;
        const final = buffer[0..w.end].*;
        return &final;
    }
}

// Writes a Zig name as its CSS one: `webkit_box_flex` is `-webkit-box-flex`. An underscore
// at either end only makes the name valid in Zig.
pub fn formatName(name: []const u8, w: *Writer) Writer.Error!void {
    const vendors = [_][]const u8{ "webkit_", "moz_", "ms_" };
    for (vendors) |vendor| {
        if (name.len > vendor.len and std.mem.startsWith(u8, name, vendor)) try w.writeByte('-');
    }
    for (std.mem.trim(u8, name, "_")) |c| try w.writeByte(if (c == '_') '-' else c);
}
