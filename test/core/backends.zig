const zx = @import("zx");
const Backend = zx.testing.Backend;

pub const tcp = [_]Backend{
    .default,
    // Off until httpz and dusty build on Zig 0.18.
    // .of("httpz", @import("server_httpz")),
    // .of("dusty", @import("server_dusty")),
};
pub const all = tcp ++ [_]Backend{.wasm};
