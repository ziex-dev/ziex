pub const Kind = enum { plain, keyword, string, number, comment, operator, param, table, column, function, alias };

pub const Token = struct {
    start: u32,
    end: u32,
    kind: Kind,
};
