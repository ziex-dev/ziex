// The query text of each grammar, for the build to compile and tests to check that against.
const queries = @import("queries");

pub fn highlights(comptime grammar: []const u8) []const u8 {
    return @field(queries, grammar).highlights ++ "\n" ++ @field(extra, grammar);
}

// Empty for those that hold no other language.
pub fn injections(comptime grammar: []const u8) []const u8 {
    const own = @field(queries, grammar).injections;
    return if (own.len > 0) own ++ "\n" ++ @field(extra_injections, grammar) else "";
}

// Where the grammars' own queries fall short, or list the exception before the rule: the last
// pattern wins here.
const extra = struct {
    const zx =
        \\(multiline_string) @lines.prefix
        \\(zx_start_tag ["<" ">"] @punctuation.bracket)
        \\(zx_end_tag ">" @punctuation.bracket)
        \\(zx_self_closing_element "<" @punctuation.bracket)
    ;
    const css =
        \\((property_name) @variable (#match? @variable "^--"))
        \\((plain_value) @variable (#match? @variable "^--"))
        \\(color_value "#" @string)
    ;
    const html =
        \\(quoted_attribute_value) @string
        \\(entity) @escape
        \\"=" @operator
    ;
    const json =
        \\(pair key: (string) @property)
        \\["{" "}" "[" "]"] @punctuation.bracket
        \\["," ":"] @punctuation.delimiter
    ;
    const javascript =
        \\(escape_sequence) @escape
        \\[(true) (false)] @boolean
    ;
    const sql = "";
};

const extra_injections = struct {
    const zx = "";
    // Data and import maps, which the rule for scripts before it takes for code.
    const html =
        \\((script_element
        \\  (start_tag (attribute (attribute_name) @_name (quoted_attribute_value (attribute_value) @_type)))
        \\  (raw_text) @injection.content)
        \\ (#eq? @_name "type")
        \\ (#match? @_type "json|importmap")
        \\ (#set! injection.language "json"))
    ;
};
