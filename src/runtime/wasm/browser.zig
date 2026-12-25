// Browser-only host functions (`__zx`), provided by `pkg/ziex/src/wasm`. Generic
// host calls go through `imports.zig`.

/// Applies the packed DomCmd buffer.
pub extern "__zx" fn flushDom(ptr: [*]const u8, len: usize) void;

/// An empty `request` turns keepalive off.
pub extern "__zx" fn wsConnect(
    ws_id: u64,
    url_ptr: [*]const u8,
    url_len: usize,
    protocols_ptr: [*]const u8,
    protocols_len: usize,
    request_ptr: [*]const u8,
    request_len: usize,
    response_ptr: [*]const u8,
    response_len: usize,
) void;
pub extern "__zx" fn wsSend(ws_id: u64, data_ptr: [*]const u8, data_len: usize, is_binary: bool) void;
pub extern "__zx" fn wsClose(ws_id: u64, code: u16, reason_ptr: [*]const u8, reason_len: usize) void;

/// Entries `[k1, v1, ...]` of the form the event came from, as JSON in a buffer the
/// host allocated (`out_ptr`); returns its length, 0 without a form.
pub extern "__zx" fn formData(event_ref: u32, out_ptr: *[*]u8) usize;

/// POSTs form `vnode_id` to server action `id` (a `handlers.IdString`), with the
/// bound states as `__$states` when there are any; the reply arrives through `__zx_cb`.
pub extern "__zx" fn submitForm(vnode_id: u64, id_ptr: [*]const u8, id_len: usize, states_ptr: [*]const u8, states_len: usize, fetch_id: u64) void;

/// `HTMLFormElement.reset()` on form `vnode_id`.
pub extern "__zx" fn resetForm(vnode_id: u64) void;

/// Logs to the JS console. level: 0 error, 1 warn, 2 info, 3 debug.
pub extern "__zx" fn log(level: u8, ptr: [*]const u8, len: usize) void;

/// Completes through `__zx_cb` (`fetch_success` / `fetch_error`) with `callback_id`.
pub extern "__zx" fn fetch(
    url_ptr: [*]const u8,
    url_len: usize,
    method_ptr: [*]const u8,
    method_len: usize,
    headers_ptr: [*]const u8,
    headers_len: usize,
    body_ptr: [*]const u8,
    body_len: usize,
    timeout_ms: u32,
    redirect: u32,
    callback_id: u64,
) void;
