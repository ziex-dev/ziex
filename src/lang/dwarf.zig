/// Points a wasm's debug info at the sources its Zig was generated or copied from.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const AT = std.dwarf.AT;
const FORM = std.dwarf.FORM;
const LNS = std.dwarf.LNS;
const LNE = std.dwarf.LNE;

const sourcemap = @import("sourcemap.zig");

// By the path of the generated file.
pub const Sources = std.array_hash_map.String(Source);

pub const Source = sourcemap.CodeMap;
const Position = sourcemap.Position;

const Section = struct {
    // From its id to its end.
    start: usize,
    end: usize,
    name: []const u8 = "",
    data: []const u8 = "",
};

fn sections(arena: Allocator, wasm: []const u8) ![]const Section {
    if (!std.mem.startsWith(u8, wasm, "\x00asm") or wasm.len < 8) return error.InvalidWasm;
    var list: std.ArrayList(Section) = .empty;
    var r: Reader = .fixed(wasm);
    r.seek = 8;
    while (r.seek < wasm.len) {
        const start = r.seek;
        const id = try r.takeByte();
        const size = try r.takeLeb128(u32);
        const body = try r.take(size);
        var section: Section = .{ .start = start, .end = r.seek };
        if (id == 0) {
            var custom: Reader = .fixed(body);
            section.name = try custom.take(try custom.takeLeb128(u32));
            section.data = body[custom.seek..];
        }
        try list.append(arena, section);
    }
    return list.items;
}

fn sectionData(list: []const Section, name: []const u8) ?[]const u8 {
    for (list) |section| if (std.mem.eql(u8, section.name, name)) return section.data;
    return null;
}

// The absolute paths in the line table.
pub fn filePaths(arena: Allocator, wasm: []const u8) ![]const []const u8 {
    var paths: std.array_hash_map.String(void) = .empty;
    const line = sectionData(try sections(arena, wasm), ".debug_line") orelse return &.{};
    var units: LineUnits = .{ .r = .fixed(line) };
    while (try units.next(arena)) |unit| {
        for (unit.files) |file| if (std.Io.Dir.path.isAbsolute(file.path)) try paths.put(arena, file.path, {});
    }
    return paths.keys();
}

pub fn remap(arena: Allocator, wasm: []const u8, sources: *const Sources) ![]const u8 {
    if (sources.count() == 0) return wasm;
    const list = try sections(arena, wasm);
    const old_line = sectionData(list, ".debug_line") orelse return wasm;

    var tables: Tables = .empty;
    var line: Writer.Allocating = .init(arena);
    var units: LineUnits = .{ .r = .fixed(old_line) };
    while (try units.next(arena)) |unit| {
        const files = try arena.alloc(?Source, unit.files.len);
        for (files, unit.files) |*source, file| source.* = sources.get(file.path);
        try tables.put(arena, unit.offset, .{ .offset = line.written().len, .files = files });
        try writeLineUnit(arena, &line.writer, unit, files);
    }

    const info: ?[]u8 = if (sectionData(list, ".debug_info")) |data| try arena.dupe(u8, data) else null;
    if (info) |data| try remapInfo(arena, data, sectionData(list, ".debug_abbrev") orelse return error.InvalidDwarf, &tables);

    var out: Writer.Allocating = .init(arena);
    try out.writer.writeAll(wasm[0..8]);
    for (list) |section| {
        const data = if (std.mem.eql(u8, section.name, ".debug_line"))
            line.written()
        else if (std.mem.eql(u8, section.name, ".debug_info"))
            info.?
        else {
            try out.writer.writeAll(wasm[section.start..section.end]);
            continue;
        };
        try out.writer.writeByte(0);
        try out.writer.writeUleb128(1 + section.name.len + data.len);
        try out.writer.writeUleb128(section.name.len);
        try out.writer.writeAll(section.name);
        try out.writer.writeAll(data);
    }
    return out.written();
}

// Line tables by their old offset.
const Tables = std.array_hash_map.Auto(u64, struct { offset: usize, files: []const ?Source });

const LineUnit = struct {
    offset: usize,
    bytes: []const u8,
    // Only version 4, which is what LLVM emits for Zig, is read further.
    header: ?Header = null,
    files: []const File = &.{},

    const Header = struct {
        line_base: i8,
        line_range: u8,
        opcode_base: u8,
        opcode_lengths: []const u8,
        // From the minimum instruction length to the file names.
        prefix: []const u8,
        program: []const u8,
    };
    const File = struct { path: []const u8, entry: []const u8 };
};

const LineUnits = struct {
    r: Reader,

    fn next(units: *LineUnits, arena: Allocator) !?LineUnit {
        const r = &units.r;
        if (r.seek == r.end) return null;
        const offset = r.seek;
        const length = try r.takeInt(u32, .little);
        if (length >= 0xfffffff0) return error.UnsupportedDwarf;
        const body = try r.take(length);
        var unit: LineUnit = .{ .offset = offset, .bytes = r.buffer[offset..r.seek] };

        var h: Reader = .fixed(body);
        if (try h.takeInt(u16, .little) != 4) return unit;
        const header_length = try h.takeInt(u32, .little);
        const start = h.seek;
        if (header_length > body.len - start) return error.InvalidDwarf;
        // Instruction length, operations per instruction and `default_is_stmt`.
        _ = try h.take(3);
        const line_base = try h.takeByteSigned();
        const line_range = try h.takeByte();
        const opcode_base = try h.takeByte();
        if (line_range == 0 or opcode_base < 10) return error.UnsupportedDwarf;
        const opcode_lengths = try h.take(opcode_base - 1);

        var dirs: std.ArrayList([]const u8) = .empty;
        try dirs.append(arena, "");
        while (true) {
            const dir = try h.takeSentinel(0);
            if (dir.len == 0) break;
            try dirs.append(arena, dir);
        }
        const prefix = body[start..h.seek];
        var files: std.ArrayList(LineUnit.File) = .empty;
        while (true) {
            const entry = h.seek;
            const name = try h.takeSentinel(0);
            if (name.len == 0) break;
            const dir = try h.takeLeb128(u32);
            _ = try h.takeLeb128(u64);
            _ = try h.takeLeb128(u64);
            if (dir >= dirs.items.len) return error.InvalidDwarf;
            try files.append(arena, .{
                .path = try std.Io.Dir.path.resolveAlloc(arena, &.{ dirs.items[dir], name }),
                .entry = body[entry..h.seek],
            });
        }
        unit.files = files.items;
        unit.header = .{
            .line_base = line_base,
            .line_range = line_range,
            .opcode_base = opcode_base,
            .opcode_lengths = opcode_lengths,
            .prefix = prefix,
            .program = body[start + header_length ..],
        };
        return unit;
    }
};

fn writeLineUnit(arena: Allocator, w: *Writer, unit: LineUnit, sources: []const ?Source) !void {
    const header = unit.header orelse return w.writeAll(unit.bytes);
    const any = for (sources) |source| {
        if (source != null) break true;
    } else false;
    if (!any) return w.writeAll(unit.bytes);

    var files: Writer.Allocating = .init(arena);
    for (unit.files, sources) |file, source| {
        if (source) |s| {
            // An absolute path needs no directory; the time and size are unknown.
            try files.writer.print("{s}\x00\x00\x00\x00", .{s.path});
        } else try files.writer.writeAll(file.entry);
    }
    try files.writer.writeByte(0);

    var program: Writer.Allocating = .init(arena);
    try writeLineProgram(&program.writer, header, sources);

    const header_length = header.prefix.len + files.written().len;
    try w.writeInt(u32, @intCast(2 + 4 + header_length + program.written().len), .little);
    try w.writeInt(u16, 4, .little);
    try w.writeInt(u32, @intCast(header_length), .little);
    try w.writeAll(header.prefix);
    try w.writeAll(files.written());
    try w.writeAll(program.written());
}

const Row = struct {
    file: u64 = 1,
    line: i64 = 1,
    column: u64 = 0,

    fn mapped(row: Row, sources: []const ?Source) !Row {
        if (row.file == 0 or row.file > sources.len) return row;
        const source = sources[@intCast(row.file - 1)] orelse return row;
        const position = source.toSource(.{ .line = std.math.cast(u64, row.line) orelse return error.InvalidDwarf, .column = row.column });
        return .{ .file = row.file, .line = @intCast(position.line), .column = position.column };
    }
};

// Addresses stay as they are; the position is written when a row needs it.
fn writeLineProgram(w: *Writer, header: LineUnit.Header, sources: []const ?Source) !void {
    var r: Reader = .fixed(header.program);
    var in: Row = .{};
    var out: Row = .{};
    while (r.seek < r.end) {
        const start = r.seek;
        const opcode = try r.takeByte();
        if (opcode >= header.opcode_base) {
            const adjusted = opcode - header.opcode_base;
            const advance = adjusted / header.line_range;
            in.line += @as(i64, header.line_base) + adjusted % header.line_range;
            const row = try in.mapped(sources);
            try writeFileAndColumn(w, &out, row);
            if (specialOpcode(header, row.line - out.line, advance)) |special| {
                try w.writeByte(special);
            } else {
                try writeLine(w, &out, row);
                if (specialOpcode(header, 0, advance)) |special| {
                    try w.writeByte(special);
                } else {
                    try w.writeByte(LNS.advance_pc);
                    try w.writeUleb128(advance);
                    try w.writeByte(LNS.copy);
                }
            }
            out.line = row.line;
            continue;
        }
        switch (opcode) {
            LNS.copy => {
                const row = try in.mapped(sources);
                try writeFileAndColumn(w, &out, row);
                try writeLine(w, &out, row);
                try w.writeByte(LNS.copy);
            },
            LNS.advance_line => in.line = std.math.add(i64, in.line, try r.takeLeb128(i64)) catch return error.InvalidDwarf,
            LNS.set_file => in.file = try r.takeLeb128(u64),
            LNS.set_column => in.column = try r.takeLeb128(u64),
            LNS.extended_op => {
                const op = try r.take(try r.takeLeb128(u32));
                try w.writeAll(header.program[start..r.seek]);
                if (op.len > 0 and op[0] == LNE.end_sequence) {
                    in = .{};
                    out = .{};
                }
            },
            LNS.fixed_advance_pc => {
                _ = try r.take(2);
                try w.writeAll(header.program[start..r.seek]);
            },
            else => {
                for (0..header.opcode_lengths[opcode - 1]) |_| _ = try r.takeLeb128(u64);
                try w.writeAll(header.program[start..r.seek]);
            },
        }
    }
}

fn specialOpcode(header: LineUnit.Header, line_delta: i64, advance: u8) ?u8 {
    const line = line_delta - header.line_base;
    if (line < 0 or line >= header.line_range) return null;
    return std.math.cast(u8, line + @as(i64, header.line_range) * advance + header.opcode_base);
}

fn writeFileAndColumn(w: *Writer, out: *Row, row: Row) !void {
    if (row.file != out.file) {
        try w.writeByte(LNS.set_file);
        try w.writeUleb128(row.file);
    }
    if (row.column != out.column) {
        try w.writeByte(LNS.set_column);
        try w.writeUleb128(row.column);
    }
    out.file = row.file;
    out.column = row.column;
}

fn writeLine(w: *Writer, out: *Row, row: Row) !void {
    if (row.line == out.line) return;
    try w.writeByte(LNS.advance_line);
    try w.writeSleb128(row.line - out.line);
    out.line = row.line;
}

const Attribute = struct { name: u64, form: u64 };
const Abbrevs = std.array_hash_map.Auto(u64, []const Attribute);

fn parseAbbrevs(arena: Allocator, section: []const u8, offset: usize) !Abbrevs {
    if (offset > section.len) return error.InvalidDwarf;
    var abbrevs: Abbrevs = .empty;
    var r: Reader = .fixed(section[offset..]);
    while (true) {
        const code = try r.takeLeb128(u64);
        if (code == 0) return abbrevs;
        _ = try r.takeLeb128(u64);
        _ = try r.takeByte();
        var attributes: std.ArrayList(Attribute) = .empty;
        while (true) {
            const attribute: Attribute = .{ .name = try r.takeLeb128(u64), .form = try r.takeLeb128(u64) };
            if (attribute.form == FORM.implicit_const) _ = try r.takeLeb128(i64);
            if (attribute.name == 0 and attribute.form == 0) break;
            try attributes.append(arena, attribute);
        }
        try abbrevs.put(arena, code, attributes.items);
    }
}

// Edits `info` in place: declarations, the call sites of inlined functions and the line table offsets.
fn remapInfo(arena: Allocator, info: []u8, abbrev_section: []const u8, tables: *const Tables) !void {
    var abbrev_tables: std.array_hash_map.Auto(u64, Abbrevs) = .empty;
    var r: Reader = .fixed(info);
    while (r.seek < info.len) {
        const length = try r.takeInt(u32, .little);
        if (length >= 0xfffffff0 or length > info.len - r.seek) return error.UnsupportedDwarf;
        const end = r.seek + length;
        const version = try r.takeInt(u16, .little);
        var address_size: u8 = 4;
        const abbrev_offset = switch (version) {
            2...4 => offset: {
                const offset = try r.takeInt(u32, .little);
                address_size = try r.takeByte();
                break :offset offset;
            },
            5 => offset: {
                const unit_type = try r.takeByte();
                address_size = try r.takeByte();
                const offset = try r.takeInt(u32, .little);
                switch (unit_type) {
                    std.dwarf.UT.compile, std.dwarf.UT.partial => {},
                    else => return error.UnsupportedDwarf,
                }
                break :offset offset;
            },
            else => return error.UnsupportedDwarf,
        };
        const abbrevs = try abbrev_tables.getOrPut(arena, abbrev_offset);
        if (!abbrevs.found_existing) abbrevs.value_ptr.* = try parseAbbrevs(arena, abbrev_section, abbrev_offset);

        var files: []const ?Source = &.{};
        while (r.seek < end) {
            const code = try r.takeLeb128(u64);
            if (code == 0) continue;
            var declaration: Place = .{};
            var call: Place = .{};
            for (abbrevs.value_ptr.get(code) orelse return error.InvalidDwarf) |attribute| {
                var form = attribute.form;
                while (form == FORM.indirect) form = try r.takeLeb128(u64);
                const start = r.seek;
                try skipForm(&r, form, version, address_size);
                const value = info[start..r.seek];
                switch (attribute.name) {
                    AT.stmt_list => if (value.len == 4) {
                        const table = tables.get(std.mem.readInt(u32, value[0..4], .little)) orelse return error.InvalidDwarf;
                        files = table.files;
                        std.mem.writeInt(u32, value[0..4], @intCast(table.offset), .little);
                    },
                    AT.decl_file => declaration.file = .{ .form = form, .bytes = value },
                    AT.decl_line => declaration.line = .{ .form = form, .bytes = value },
                    AT.decl_column => declaration.column = .{ .form = form, .bytes = value },
                    AT.call_file => call.file = .{ .form = form, .bytes = value },
                    AT.call_line => call.line = .{ .form = form, .bytes = value },
                    AT.call_column => call.column = .{ .form = form, .bytes = value },
                    else => {},
                }
            }
            declaration.remap(files);
            call.remap(files);
        }
        if (r.seek != end) return error.InvalidDwarf;
    }
}

const Place = struct {
    file: Constant = .{},
    line: Constant = .{},
    column: Constant = .{},

    fn remap(place: Place, files: []const ?Source) void {
        const file = place.file.get() orelse return;
        if (file == 0 or file > files.len) return;
        const source = files[@intCast(file - 1)] orelse return;
        const position = source.toSource(.{ .line = place.line.get() orelse return, .column = place.column.get() orelse 0 });
        place.line.set(position.line);
        place.column.set(position.column);
    }
};

const Constant = struct {
    form: u64 = 0,
    bytes: []u8 = &.{},

    fn get(constant: Constant) ?u64 {
        return switch (constant.form) {
            FORM.data1, FORM.data2, FORM.data4, FORM.data8 => std.mem.readVarInt(u64, constant.bytes, .little),
            FORM.udata => value: {
                var r: Reader = .fixed(constant.bytes);
                break :value r.takeLeb128(u64) catch null;
            },
            else => null,
        };
    }

    // The size can't change, so a value that doesn't fit becomes 0, for unknown.
    fn set(constant: Constant, value: u64) void {
        const is_leb = constant.form == FORM.udata;
        const bits: usize = constant.bytes.len * @as(usize, if (is_leb) 7 else 8);
        var rest = if (bits < 64 and value >> @intCast(bits) != 0) 0 else value;
        for (constant.bytes, 1..) |*byte, i| {
            if (is_leb) {
                byte.* = @as(u8, @as(u7, @truncate(rest))) | @as(u8, if (i < constant.bytes.len) 0x80 else 0);
                rest >>= 7;
            } else {
                byte.* = @truncate(rest);
                rest >>= 8;
            }
        }
    }
};

fn skipForm(r: *Reader, form: u64, version: u16, address_size: u8) !void {
    const size: usize = switch (form) {
        FORM.flag_present, FORM.implicit_const => 0,
        FORM.data1, FORM.ref1, FORM.flag, FORM.strx1, FORM.addrx1 => 1,
        FORM.data2, FORM.ref2, FORM.strx2, FORM.addrx2 => 2,
        FORM.strx3, FORM.addrx3 => 3,
        FORM.data4, FORM.ref4, FORM.strx4, FORM.addrx4, FORM.strp, FORM.line_strp, FORM.sec_offset, FORM.strp_sup, FORM.ref_sup4 => 4,
        FORM.data8, FORM.ref8, FORM.ref_sig8, FORM.ref_sup8 => 8,
        FORM.data16 => 16,
        FORM.addr => address_size,
        FORM.ref_addr => if (version == 2) address_size else 4,
        FORM.sdata, FORM.udata, FORM.ref_udata, FORM.strx, FORM.addrx, FORM.loclistx, FORM.rnglistx => {
            while (try r.takeByte() & 0x80 != 0) {}
            return;
        },
        FORM.string => {
            _ = try r.takeSentinel(0);
            return;
        },
        FORM.block1 => try r.takeByte(),
        FORM.block2 => try r.takeInt(u16, .little),
        FORM.block4 => try r.takeInt(u32, .little),
        FORM.block, FORM.exprloc => try r.takeLeb128(u32),
        else => return error.UnsupportedDwarf,
    };
    _ = try r.take(size);
}
