/// What editing needs to know about a language: its brackets, comments and indentation.
const Language = @This();

const std = @import("std");

pub const Pair = struct {
    open: []const u8,
    close: []const u8,
    // Not closed inside strings and comments, where quotes are often apostrophes.
    in_text: bool = false,
};

pub const Block = struct { open: []const u8, close: []const u8 };

name: []const u8,
// The LSP `languageId`.
id: []const u8,
extensions: []const []const u8 = &.{},
line_comment: ?[]const u8 = null,
block_comment: ?Block = null,
// Matched, and indented between.
brackets: []const Pair = &default_brackets,
// Closed as they are typed, and put around a selection.
auto_close: []const Pair = &(default_brackets ++ default_quotes),
// Repeated by Enter when a line starts with one.
continued: []const []const u8 = &.{},
// Characters besides letters, digits and `_` that are part of a word.
word_chars: []const u8 = "",
// `<a>` gets its `</a>`, and Enter indents between them.
tags: bool = false,
tab_size: u8 = 4,
// The `syntax` module can have a grammar for it.
grammar: bool = false,
// How `lexer.zig` colors it without one.
lexing: Lexing = .none,
quotes: []const u8 = "\"'`",
keywords: []const []const u8 = &.{},

pub const Lexing = enum { none, code, config, markdown };

pub const default_brackets = [_]Pair{
    .{ .open = "{", .close = "}", .in_text = true },
    .{ .open = "(", .close = ")", .in_text = true },
    .{ .open = "[", .close = "]", .in_text = true },
};
pub const default_quotes = [_]Pair{ .{ .open = "\"", .close = "\"" }, .{ .open = "'", .close = "'" }, .{ .open = "`", .close = "`" } };

const zig_quotes = [_]Pair{ .{ .open = "\"", .close = "\"" }, .{ .open = "'", .close = "'" } };

pub const plain: Language = .{ .name = "Text", .id = "plaintext", .extensions = &.{".txt"}, .auto_close = &default_brackets };
pub const zig: Language = .{
    .name = "Zig",
    .id = "zig",
    .extensions = &.{ ".zig", ".zon" },
    .line_comment = "//",
    .auto_close = &(default_brackets ++ zig_quotes),
    .continued = &.{ "///", "//!", "\\\\" },
    .word_chars = "@",
    .grammar = true,
    .lexing = .code,
    .quotes = "\"'",
    .keywords = &zig_keywords,
};
pub const zx: Language = .{
    .name = "ZX",
    .id = "zx",
    .extensions = &.{ ".zx", ".mdzx" },
    .line_comment = "//",
    .auto_close = &(default_brackets ++ default_quotes),
    .continued = &.{ "///", "//!", "\\\\" },
    .word_chars = "@",
    .tags = true,
    .grammar = true,
    .lexing = .code,
    .quotes = "\"'",
    .keywords = &zig_keywords,
};
pub const html: Language = .{ .name = "HTML", .id = "html", .extensions = &.{ ".html", ".htm", ".svg", ".xml" }, .block_comment = .{ .open = "<!--", .close = "-->" }, .word_chars = "-", .tags = true, .tab_size = 2, .grammar = true };
pub const css: Language = .{ .name = "CSS", .id = "css", .extensions = &.{".css"}, .block_comment = .{ .open = "/*", .close = "*/" }, .auto_close = &(default_brackets ++ zig_quotes), .word_chars = "-", .tab_size = 2, .grammar = true, .lexing = .config };
pub const json: Language = .{ .name = "JSON", .id = "json", .extensions = &.{ ".json", ".jsonc" }, .line_comment = "//", .auto_close = &(default_brackets ++ [_]Pair{.{ .open = "\"", .close = "\"" }}), .tab_size = 2, .grammar = true, .lexing = .code, .quotes = "\"" };
pub const javascript: Language = .{ .name = "JavaScript", .id = "javascript", .extensions = &.{ ".js", ".mjs", ".cjs", ".jsx", ".ts", ".tsx" }, .line_comment = "//", .block_comment = .{ .open = "/*", .close = "*/" }, .word_chars = "$", .tab_size = 2, .grammar = true, .lexing = .code, .keywords = &c_keywords };
pub const sql: Language = .{ .name = "SQL", .id = "sql", .extensions = &.{".sql"}, .line_comment = "--", .block_comment = .{ .open = "/*", .close = "*/" }, .tab_size = 2 };
pub const markdown: Language = .{ .name = "Markdown", .id = "markdown", .extensions = &.{ ".md", ".markdown" }, .auto_close = &default_brackets, .block_comment = .{ .open = "<!--", .close = "-->" }, .lexing = .markdown };

// Families without a grammar, close enough to share their colors.
pub const c_like: Language = .{
    .name = "Code",
    .id = "c",
    .extensions = &.{ ".c", ".h", ".cc", ".cpp", ".cxx", ".hh", ".hpp", ".m", ".mm", ".java", ".kt", ".kts", ".cs", ".swift", ".dart", ".go", ".php", ".scala", ".gradle", ".proto", ".glsl", ".wgsl" },
    .line_comment = "//",
    .block_comment = .{ .open = "/*", .close = "*/" },
    .lexing = .code,
    .keywords = &c_keywords,
};
pub const rust: Language = .{
    .name = "Rust",
    .id = "rust",
    .extensions = &.{".rs"},
    .line_comment = "//",
    .block_comment = .{ .open = "/*", .close = "*/" },
    .auto_close = &(default_brackets ++ [_]Pair{.{ .open = "\"", .close = "\"" }}),
    .lexing = .code,
    // Not `'`, which starts lifetimes.
    .quotes = "\"",
    .keywords = &rust_keywords,
};
pub const script: Language = .{
    .name = "Script",
    .id = "shellscript",
    .extensions = &.{ ".sh", ".bash", ".zsh", ".fish", ".py", ".rb", ".pl", ".r", ".ex", ".exs", ".jl", ".nix", ".tf", ".cmake", ".mk", "Makefile", "Dockerfile", "Containerfile", "justfile", "Gemfile", "Rakefile", "CMakeLists.txt", ".bashrc", ".zshrc", ".profile" },
    .line_comment = "#",
    .lexing = .code,
    .keywords = &script_keywords,
};
pub const lua: Language = .{ .name = "Lua", .id = "lua", .extensions = &.{".lua"}, .line_comment = "--", .block_comment = .{ .open = "--[[", .close = "]]" }, .lexing = .code, .quotes = "\"'", .keywords = &script_keywords };
pub const yaml: Language = .{ .name = "YAML", .id = "yaml", .extensions = &.{ ".yml", ".yaml" }, .line_comment = "#", .tab_size = 2, .lexing = .config };
pub const toml: Language = .{ .name = "TOML", .id = "toml", .extensions = &.{ ".toml", "Cargo.lock" }, .line_comment = "#", .lexing = .config };
pub const ini: Language = .{ .name = "INI", .id = "ini", .extensions = &.{ ".ini", ".cfg", ".conf", ".properties", ".env", ".editorconfig", ".npmrc", ".gitignore", ".gitattributes", ".gitmodules", ".dockerignore" }, .line_comment = "#", .lexing = .config };
pub const scss: Language = .{ .name = "SCSS", .id = "scss", .extensions = &.{ ".scss", ".sass", ".less" }, .line_comment = "//", .block_comment = .{ .open = "/*", .close = "*/" }, .word_chars = "-", .tab_size = 2, .lexing = .config };

const zig_keywords = words("addrspace align allowzero and anyframe anytype asm break callconv catch comptime const continue defer else enum errdefer error export extern fn for if inline linksection noalias noinline nosuspend opaque or orelse packed pub resume return struct suspend switch test threadlocal try union unreachable var volatile while");
const c_keywords = words("abstract as async auto await break case catch chan class const constexpr continue data default defer delete do else enum explicit export extends extension extern final finally fn for foreach from func function get go goto guard if implements import in init inline instanceof interface internal is lateinit let map match message mutating namespace new object of operator oneof out override package private protected protocol public range readonly record repeated return rpc sealed select service set sizeof static struct super suspend switch template this throw throws trait try type typedef typename typeof union unsigned use using val var virtual void volatile when where while with yield");
const rust_keywords = words("as async await break const continue crate dyn else enum extern fn for if impl in let loop macro_rules match mod move mut pub ref return self Self static struct super trait type unsafe use where while");
const script_keywords = words("and as assert async await begin break case class continue def del do done elif else elseif elsif end ensure esac except export extends finally for foreach from function global goto if import in include is lambda let local loop module next nonlocal not or pass raise repeat require rescue return self set source super then try unless until var when while with yield " ++
    "ADD ARG CMD COPY ENTRYPOINT ENV EXPOSE FROM HEALTHCHECK LABEL RUN SHELL USER VOLUME WORKDIR");

fn words(comptime list: []const u8) [std.mem.countScalar(u8, list, ' ') + 1][]const u8 {
    @setEvalBranchQuota(20_000);
    var out: [std.mem.countScalar(u8, list, ' ') + 1][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, list, ' ');
    for (&out) |*w| w.* = it.next().?;
    return out;
}

pub const known = [_]*const Language{ &zig, &zx, &html, &css, &json, &javascript, &sql, &markdown, &c_like, &rust, &script, &lua, &yaml, &toml, &ini, &scss, &plain };

pub fn of(path: []const u8) *const Language {
    for (known) |l| for (l.extensions) |e| if (std.ascii.endsWithIgnoreCase(path, e)) return l;
    return &plain;
}

pub fn byId(id: []const u8) ?*const Language {
    for (known) |l| if (std.mem.eql(u8, l.id, id)) return l;
    return null;
}

pub fn isWordChar(self: *const Language, cp: u21) bool {
    return cp < 0x80 and std.mem.findScalar(u8, self.word_chars, @intCast(cp)) != null;
}

pub fn closer(self: *const Language, open: []const u8) ?[]const u8 {
    for (self.brackets) |b| if (std.mem.eql(u8, b.open, open)) return b.close;
    return null;
}

const void_tags = std.StaticStringMap(void).initComptime(.{ .{"area"}, .{"base"}, .{"br"}, .{"col"}, .{"embed"}, .{"hr"}, .{"img"}, .{"input"}, .{"link"}, .{"meta"}, .{"source"}, .{"track"}, .{"wbr"} });

// The name of the element that `before`, ending just before a `>`, opens. Null for comparisons,
// arrows, and elements without an end.
pub fn openedTag(before: []const u8) ?[]const u8 {
    if (before.len == 0) return null;
    const last = before[before.len - 1];
    if (last == '/' or last == '=' or last == '-' or (last == ' ' and std.mem.findScalar(u8, before, '=') == null)) return null;
    // Back to the tag's `<`, past `{expressions}` and strings.
    var depth: usize = 0;
    var i = before.len;
    while (i > 0) {
        i -= 1;
        switch (before[i]) {
            '}' => depth += 1,
            '{' => depth = std.math.sub(usize, depth, 1) catch return null,
            '"', '\'', '`' => |q| i = std.mem.findScalarLast(u8, before[0..i], q) orelse return null,
            '>', ';' => if (depth == 0) return null,
            '<' => if (depth == 0) break,
            else => {},
        }
    } else return null;
    const name = before[i + 1 ..];
    var n: usize = 0;
    while (n < name.len and (std.ascii.isAlphanumeric(name[n]) or name[n] == '.' or name[n] == '-' or name[n] == '_')) n += 1;
    // `<>` is a fragment.
    if (n == 0) return if (name.len == 0 and (i == 0 or !std.ascii.isAlphanumeric(before[i - 1]))) "" else null;
    if (!std.ascii.isAlphabetic(name[0])) return null;
    if (i > 0 and (std.ascii.isAlphanumeric(before[i - 1]) or before[i - 1] == ')' or before[i - 1] == '<')) return null;
    if (n < name.len and !std.ascii.isWhitespace(name[n])) return null;
    return if (void_tags.has(name[0..n])) null else name[0..n];
}

test "language > by file name" {
    try std.testing.expectEqualStrings("ZX", of("pages/page.zx").name);
    try std.testing.expectEqualStrings("Zig", of("build.zig.zon").name);
    try std.testing.expectEqualStrings("Text", of("LICENSE").name);
}

test "language > tags" {
    const t = std.testing;
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "<div", "div" },
        .{ "  return (<ui.Button kind={if (a > b) x else y} class=\"a>b\"", "ui.Button" },
        .{ "<", "" },
        .{ "<br", null },
        .{ "<img /", null },
        .{ "if (a <b", "b" },
        .{ "a<b", null },
        .{ "const f = () =", null },
        .{ "</div", null },
        .{ "x", null },
        .{ "", null },
    };
    for (cases) |c| {
        const got = openedTag(c[0]);
        if (c[1]) |want| try t.expectEqualStrings(want, got orelse return error.NoTag) else try t.expectEqual(null, got);
    }
}
