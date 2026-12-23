const zx = @import("zx");
const Backend = zx.testing.Backend;

pub const tcp = [_]Backend{
    .default,
    .of("httpz", @import("server_httpz")),
    .of("dusty", @import("server_dusty")),
};
pub const all = tcp ++ [_]Backend{.wasm};
