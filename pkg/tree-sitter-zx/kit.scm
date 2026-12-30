(multiline_string) @lines.prefix
(zx_start_tag ["<" ">"] @punctuation.bracket)
(zx_end_tag ">" @punctuation.bracket)
(zx_self_closing_element "<" @punctuation.bracket)
