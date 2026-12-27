// On its own so `zx dev` can log requests without the server.
pub const Status = enum {
    hit,
    miss,
    skip,
    disabled,
};
