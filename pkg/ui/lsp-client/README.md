# LSP client

The client side of the [Language Server Protocol](https://microsoft.github.io/language-server-protocol/), on [lsp-kit](https://github.com/ziex-dev/lsp-kit)'s types. It does no I/O of its own, so it runs anywhere, including freestanding wasm: the app sends its messages and hands it the answers.

It takes care of the handshake, position encodings, keeping documents in sync with incremental edits, matching answers to requests, cancellation, registered capabilities, and the server's own requests.

```zig
const lsp = @import("lsp_client");

var client: lsp.Client = .init(gpa, .{
    .send = send, // fn (ctx: ?*anyopaque, message: []const u8) anyerror!void
    .root_uri = "file:///project",
    .handler = .{ .diagnostics = diagnostics },
});
defer client.deinit();

try client.start();
const doc = try client.open("file:///project/main.zig", "zig", text);
try client.edit(doc, &.{.{ .from = 0, .to = 0, .insert = "// hi\n" }});

// For each message from the server, without its `Content-Length` header:
try client.receive(message);
```

- `request` asks for any method in the specification, and `supports` says whether the server has it.
- `flush` sends the edits made so far; asking about a document does too.
- `disconnected` is for a server that crashed. `start` then opens the documents again.
- `results` reads the answers that come in several forms, such as definitions and hovers.
- `uri` compares and converts file URIs.

[`../editor`](../editor) has the editor's side of it, in `Server.zig`.

## Tests

`zig build test` in `pkg/ui`
