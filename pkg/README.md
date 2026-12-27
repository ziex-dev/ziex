# Ziex Packages

Subpackages that are published separately or consumed by the root Ziex project.

| Package | Platform/Lang | Description |
|---------|---------------|-------------|
| `ziex` | NPM/JavaScript | Ziex JavaScript bindings for browser, Cloudflare, Vercel, and more |
| `@ziex` | NPM/JavaScript | @ziex org on NPM for CLI-related packages |
| `adapters` | Zig | Adapters for Ziex (zx.db (SQLite), zx.kv (FS)) |
| `server-httpz` | Zig | httpz as the server backend, instead of the default std one |
| `server-dusty` | Zig | dusty as the server backend, optionally on the zio event loop |
| `wasm-libc` | Zig | libc and libc++ for C and C++ code in freestanding wasm, from Zig's own libc |
| `ui` | Zig | What the site and the devtool share: icons, the SQL studio, the storage explorer, the [code editor](./ui/editor) and its [LSP client](./ui/lsp-client) |
| `create-ziex` | NPM/JavaScript | `npm init ziex` or `bun create ziex` |
| `playground` | Zig | Interactive Zig development environment |
| `plugin-bun` | NPM/JavaScript | Bun plugin for the Zig build system |
| `plugin-system` | Zig | Shared helpers for Zig build plugins |
| `plugin-tailwindcss` | Zig | Tailwind CSS plugin for the Zig build system |
| `plugin-esbuild` | Zig | esbuild plugin for the Zig build system |
| `plugin-typescript` | Zig | TypeScript (`tsc`) plugin for the Zig build system |
| `plugin-npm` | Zig | Cached `npm install` with a Zig-managed Node.js for the Zig build system |
| `plugin-workerd` | Zig | Runs Cloudflare Workers on a Zig-managed workerd |
| `tree-sitter-zx` | Tree-Sitter (C) | Tree-Sitter parser for .zx files |
| `tree-sitter-mdzx` | Tree-Sitter (C) | Tree-Sitter parser for .mdzx / .md files |

## Zig build plugins

Developed under `pkg/plugin-*` in this monorepo; released to standalone
`ziex-dev/plugin-*` repos on each Ziex release for `zig fetch`.

See **[PLUGINS.md](./PLUGINS.md)** for consumer setup (`build.zig.zon` +
`@import` + `addBuild`).
