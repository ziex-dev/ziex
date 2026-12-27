<p align="center">
    <img src="https://raw.githubusercontent.com/ziex-dev/branding/main/banner-animated.svg" alt="Ziex banner" width="100%" />
</p>

A full-stack web framework for Zig. Declarative UI components using familiar patterns, with full access to Zig's control flow.

Ziex combines the power and performance of Zig with the expressiveness and simplicity of declarative UI, enabling you to build fast, type-safe web applications.


<p align="center">
  <a href="https://ziex.dev">Website</a> ·
  <a href="https://ziex.dev/learn">Docs</a> ·
  <a href="https://ziex.dev/playground">Playground</a> ·
  <a href="https://ziex.dev/r/discord">Discord</a>
</p>

## Getting Started

### 1. Installing CLI (optional)

```bash
# macOS/Linux
curl -fsSL https://ziex.dev/install | bash

# Windows
powershell -c "irm ziex.dev/install.ps1 | iex"
```


### 2. Initializing Project

```powershell
zx init
# or
npm create ziex
# or
git clone https://github.com/ziex-dev/template-starter my-app
cd my-app && zig build dev
```

You will need [compatible](#versions) Zig version when using the Ziex CLI (`zx`), or you can use the `Node` template from `npm create ziex`

Read [Getting Started →](https://ziex.dev/learn) for more details.

## At a Glance

<a href="https://ziex.dev/playground#template=app"><img src="https://ziex.dev/snippet/app.svg?v=2" alt="A Ziex page with a counter component: the + button updates on the client, the - button through a server event"></a>

Try this in [Playground →](https://ziex.dev/playground#template=app)

## Features

- **Declarative UI**: Declarative UI components using with full access to Zig's control flow.
- **Full-Stack Capabilities**: Build both frontend and backend of web application.
- **Fast**: Significantly faster at SSR than many other frameworks.
- **Familiar Syntax**: Familiar JSX-like syntax, or plain HTML-style markup, with full access to Zig's control flow.
- **Server-side Rendering**: Render per request on the server for dynamic data, auth, and personalized pages for best performance and SEO.
- **Static Site Generation**: Pre-render pages at build/export time into static HTML for fast CDN delivery.
- **File System Routing**: Folder structure defines routes.
- **Client-side Rendering**: Client-side rendering with Zig for building interactive experiences.
- **Developer Tooling**: CLI, hot reload, and editor extensions for the best DX.

## Versions

| Zig      | Ziex                                                                              | Branch     | Status      |
| -------- | --------------------------------------------------------------------------------- | ---------- | ----------- |
| `0.17.x` |                                                                                   | `main`     | Development |
| `0.17.x` | [`0.2.0`](https://github.com/ziex-dev/ziex/releases/tag/v0.2.0)                   |            | **Latest**  |
| `0.17.x` | [`0.1.0`](https://github.com/ziex-dev/ziex/releases/tag/v0.1.0)                   |            | Outdated    |
| `0.16.x` | [`0.1.0-dev.1259`](https://github.com/ziex-dev/ziex/releases/tag/v0.1.0-dev.1259) | `zig-0.16` | Outdated    |
| `0.15.x` | [`0.1.0-dev-1050`](https://github.com/ziex-dev/ziex/releases/tag/v0.1.0-dev.1050) | `zig-0.15` | Outdated    |

## Roadmap

[`0.1.0`](https://github.com/ziex-dev/ziex/releases/tag/v0.1.0) was the first public release. [`0.2.0`](https://github.com/ziex-dev/ziex/releases/tag/v0.2.0), on `Zig 0.17.0`, focuses on batteries included. Next is [`0.3.0`](https://github.com/ziex-dev/ziex/milestone/7), targeting `Zig 0.18.0`, with a focus on stability and bug fixes. See the [roadmap](https://github.com/ziex-dev/ziex/milestones) for more.

The [`1.0.0`](https://github.com/ziex-dev/ziex/milestone/6) release will signify long-term support for that major version, receiving bug fixes and minor updates.

## Community

- [Discord](https://ziex.dev/r/discord)
- [Topic on Ziggit](https://ziex.dev/r/ziggit)
- [Project on Zig Discord Community](https://ziex.dev/r/zig-discord) (Join Zig Discord first: https://discord.gg/zig)
- [Codeberg Mirror](https://codeberg.org/ziex/ziex) - Ziex repository mirror on Codeberg
- [ziex.dev](https://github.com/ziex-dev/ziex/tree/main/site) - Official documentation site of Ziex made using Ziex.

## Contributing

Contributions are welcome! Trying out Ziex, reporting issues (especially edge cases), and providing feedback are greatly appreciated. You can also look through the [open issues](https://github.com/ziex-dev/ziex/issues) to find something to work on.
