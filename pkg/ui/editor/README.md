# Editor

A code editor for the browser, written in Zig. The site's playground and the SQL studio use it. It is part of the `ui` package, with these modules:

| Module | What it is |
|--------|------------|
| `editor_core` | The text and everything that edits it: selections, undo, commands, keys, search, folding, snippets. Needs no browser |
| `editor` | `View` draws a `Buffer` in the page; `Server` connects buffers to a language server |
| `syntax` | Highlighting and folding with tree-sitter, for the `grammars` asked for. Links C, so it goes in a Web Worker |

## Setup

`build.zig`, where `zx` is what `ziex.init` returns:

```zig
const ui = b.dependency("ui", .{});
const editor_mod = ui.module("editor");
editor_mod.addImport("zx", zx.zx_module); // before anything that imports it is added
zx.addImport("editor", editor_mod);
zx.addImport("editor_core", ui.module("editor_core"));

const worker = zx.worker("pages/code").?; // app/pages/code/worker.zig
const dep = b.dependency("ui", .{
    .target = worker.libcTarget(),
    .optimize = worker.optimize,
    .grammars = @as([]const []const u8, &.{ "zx", "css" }), // also html, json, javascript, sql
});
worker.linkLibc(dep.module("syntax"));
worker.addImport("syntax", dep.module("syntax"));
worker.addImport("editor_core", dep.module("editor_core"));
```

Pages also need the stylesheet, `ui.namedLazyPath("editor.css")`. Its colors and fonts are `--zxe-*` variables, to be set on `.zxe`.

`worker.zig`:

```zig
const highlighting = @import("editor_core").highlight;
const Service = @import("syntax").Service;

var made: ?Service = null;

fn service() *Service {
    if (made == null) made = .init(zx.allocator);
    return &made.?;
}

pub fn highlight(arena: std.mem.Allocator, request: highlighting.Request) !highlighting.Response {
    return service().highlight(arena, request);
}

pub fn close(id: u32) void {
    service().close(id);
}
```

Put `{zx.Worker.preload(@import("worker.zig"))}` in the page, so the worker starts before the client wasm has loaded.

The build parses the grammars' queries (`syntax/precompile.zig`) and links them as constants. If a tree-sitter upgrade changes its private query structs, that step or the tests fail; the fields to write are in `precompile.c`.

## Use

```zig
const editor = @import("editor");

const view = try editor.View.mount(host, .{ .label = "Code", .highlighter = .{ .highlight = highlight, .close = close } });
const buffer = try editor.Buffer.create("file:///main.zig", text, .of("main.zig"), .{});
buffer.watcher = .{ .changed = changed };
view.show(buffer);
```

`highlight` and `close` call the worker. Languages without a grammar can use `editor_core.lexer.highlight`, which has basic colors and runs on the page. A buffer keeps its text, undo history, selections, folds and scroll position while another one is shown.

- `View.Options` has the app's own keys (`actions`), and what to do with links and definitions in other files.
- `Buffer.provider` answers for completion, hovers, signatures, definitions, symbols, renames, code actions and formatting. `Server.attach` sets it to a language server; an app can also give its own, as `../component/studio/assist.zig` does.
- Callbacks run during the editor's events. Do work that suspends the page, like calling a worker, from a timer.

F1 lists every command and its key.

## Tests

`zig build test` in `pkg/ui` runs the tests that need no browser, with all the grammars.
