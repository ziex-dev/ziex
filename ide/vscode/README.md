# Ziex

[Ziex](https://ziex.dev) is a full-stack web framework for Zig.

## Zig toolchain

Zig does not need to be on your `PATH`. The extension uses the first of:

1. The `zig.path` setting of the [Zig extension](https://marketplace.visualstudio.com/items?itemName=ziglang.vscode-zig)
2. A Zig installed by the Zig extension matching the project's `minimum_zig_version`
3. `zig` on `PATH`
4. The newest Zig installed by the Zig extension

## Language server

The server starts when you open a `.zx` or `.mdzx` file, from the nearest project whose
`build.zig` has a `zx` step. It runs `zx lsp`, or
`zig build zx -Dziex-lsp=true -- lsp` when the `zx` CLI is not installed.

Configure it under **Settings › Extensions › Ziex**:

```jsonc
{
  "ziex.lsp.inlayHintsShowBuiltin": true,
  // Other ZLS options, by their ZLS name
  "ziex.lsp.additionalOptions": { "skip_std_references": true },
  "editor.inlayHints.enabled": "on"
}
```

Unset `ziex.lsp.*` options fall back to your Zig extension settings
(`zig.zls.*`, `zig.libPath`). See the [editor guide](https://github.com/ziex-dev/ziex/blob/main/ide/README.md) for the Ziex
defaults.

## Debugging

Both debuggers use the app that `zx dev` runs, with breakpoints, stepping and variables in
`.zx` and `.zig` files. Start them from **Run and Debug**, together if you like.

### Server

**Ziex: Debug Server** attaches to the running app, and stays attached when a rebuild
restarts it. With a `.zx` file open, F5 does the same.

It runs `zx dap`, or `zig build zx -- dap` when the `zx` CLI is not installed. See the
[editor guide](https://github.com/ziex-dev/ziex/blob/main/ide/README.md#debugger) for what it needs.

### Client

**Ziex: Debug in Chrome**, under **Web App (Chrome)…**, stops in client components. It needs the
[WebAssembly DWARF Debugging](https://marketplace.visualstudio.com/items?itemName=ms-vscode.wasm-dwarf-debugging)
extension. Values are evaluated as C++, so a field behind a pointer is `self->field`.

### launch.json

```json
{
  "version": "0.2.0",
  "configurations": [
    {
      "type": "ziex",
      "request": "attach",
      "name": "Ziex: Debug Server"
    },
    {
      "type": "chrome",
      "request": "launch",
      "name": "Ziex: Debug in Chrome",
      "url": "http://localhost:3000",
      "webRoot": "${workspaceFolder}"
    }
  ]
}
```

Change `url` if `zx dev` uses another port. Set `lldbDap` to use a specific `lldb-dap`.
