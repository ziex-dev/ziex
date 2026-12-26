# Editor support

Setup guides: [VS Code](vscode/README.md), [Neovim](neovim/README.md),
[Helix](helix/README.md), [Zed](zed/README.md), [Emacs](emacs/README.md).

## Language server

Every editor runs the same server, `zx lsp`. It handles ZX markup itself
(completion, hover, formatting, diagnostics) and forwards Zig features to an
embedded [ZLS](https://github.com/zigtools/zls).

When the `zx` CLI is not on `PATH`, the editors build and run the server from
your project instead:

```sh
zig build zx -Dziex-lsp=true --release=fast -- lsp
```

## Debugger

`zx dap` is a [debug adapter](https://microsoft.github.io/debug-adapter-protocol/) for the
server side of the app that `zx dev` runs, with breakpoints, stepping and variables in
`.zx` and `.zig` files. It attaches to the running app, and stays attached when a rebuild
restarts it. Each editor guide shows how to start it.

It uses `lldb-dap` from LLDB 18 or later: part of Xcode on macOS, and usually in the `lldb`
package on Linux. On Linux, attaching may also need
`sudo sysctl kernel.yama.ptrace_scope=0`. Windows isn't supported yet.

The adapter takes `attach` requests with these arguments, all optional:

| Argument | Description |
| --- | --- |
| `cwd` | Where `zx dev` was started, to tell running apps apart. Default: the adapter's directory |
| `pid` | The app to attach to, when `zx dev` runs several |
| `initCommands`, `postRunCommands` | LLDB commands to run before and after attaching |

To use a specific `lldb-dap`, start the adapter with `zx dap --lldb-dap <path>`.

Notes:

- Code that runs before the debugger is attached, such as `main`, isn't stopped in.
- While the app is paused, a rebuild waits until you continue.
- Without the `zx` CLI, `zig build zx -- dap` starts the same adapter.
- Client components run in the browser. Debug those in Chrome, with the
  [C/C++ DevTools Support](https://chromewebstore.google.com/detail/cc++-devtools-support-dwa/pdcpmagijalfljmkmjngeonclgbbannb)
  extension, or in [VS Code](vscode/README.md#client).

## Settings

The embedded ZLS takes the standard
[ZLS options](https://github.com/zigtools/zls/blob/master/src/Config.zig),
read from your editor's `zls` settings section (Helix sends them as
`initializationOptions`). Changes apply without a restart. Each editor guide
shows where to put them.

Ziex changes a few ZLS defaults to cut inlay hint noise in page code:

| Option | Ziex default | ZLS default |
| --- | --- | --- |
| `inlay_hints_show_builtin` | `false` | `true` |
| `inlay_hints_show_struct_literal_field_type` | `false` | `true` |
| `inlay_hints_hide_redundant_param_names` | `true` | `false` |
| `inlay_hints_hide_redundant_param_names_last_token` | `true` | `false` |

Notes:

- Inlay hints are never shown inside markup, and must also be enabled in the
  editor.
- `modules` and `import_extensions` come from your `build.zig`. Do not set them.
- Diagnostics in `.zx` files come from `zx lsp` (ZX syntax plus Zig
  `ast-check`), so ZLS diagnostic options such as `warn_style` have no effect.
- In `.mdzx` files, Zig features work in the frontmatter and in ZX elements;
  markdown prose has none. Formatting formats the frontmatter only. Renaming a
  field that the markdown body uses is not supported.
