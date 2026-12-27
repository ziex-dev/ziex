# Contributing to Ziex

Thanks for taking the time to contribute! We welcome bug reports, feature ideas, documentation fixes, and pull requests.

> **Note:** This guide is a work in progress.

## Reporting Bugs

Open an issue on [GitHub Issues](https://github.com/ziex-dev/ziex/issues). Include a minimal reproduction or a share link from the [Playground](https://ziex.dev/playground) if you can.

There is no required format. Write it however you like; getting the report out matters more than formatting it.

Not sure if it's a bug? Ask on [Discord](https://ziex.dev/r/discord) first.

## Suggesting Enhancements

Feature requests, documentation ideas, and general feedback are all welcome. Start a conversation on [Discord](https://ziex.dev/r/discord), or open a [GitHub Issue](https://github.com/ziex-dev/ziex/issues) if you feel strongly about it.

## Development Setup

**Requirements:** Zig ([required version](../build.zig.zon#L8)). Node.js 24+ is optional and only needed for the JS package tests.

1. Clone the repository:
   ```bash
   git clone https://github.com/ziex-dev/ziex
   cd ziex
   ```
2. Build the Ziex CLI:
   ```bash
   zig build
   ```
3. Run the tests:
   ```bash
   zig build test
   ```
   If `node` (24+) is on your `PATH`, this also runs the `pkg/ziex` and `pkg/create-ziex` tests. Otherwise they are skipped. `E2E_CLI=1 zig build test` adds the slow ones: the `zx` CLI building and running whole apps, and a few performance checks.

End-to-end tests use Playwright (`npm ci` in [test](../test) first):

- `zig build e2e` tests the framework through the fixtures in [test/e2e/app](../test/e2e/app). Tests are grouped by feature: `specs/app/routing/error.spec.ts` tests the pages in `app/pages/routing/error`.
- `zig build e2e` in [site](../site) tests the website with `test/e2e/specs/site`. CI runs it only when the site changes.

## Project Structure

Ziex is a monorepo. Most of the core code lives in [src](../src).

| Folder | Contents |
| --- | --- |
| [src](../src) | Core Zig source: language (parser, transpiler), runtime, CLI, LSP, and build system |
| [pkg](../pkg) | npm packages, `create-ziex`, plugins, database drivers, and tree-sitter grammars |
| [site](../site) | Website and docs ([ziex.dev](https://ziex.dev)), built with Ziex |
| [test](../test) | Unit, snapshot, fuzz, and end-to-end tests |
| [ide](../ide) | Editor support (VS Code, Zed, Neovim, Helix, Emacs) and browser devtools |
| [tools](../tools) | Scripts for releases, changelogs, docs generation, and syncing |
| [templates](../templates) | Starter and deployment templates (Vercel, Cloudflare, Node, and more) |

### Architecture

Ziex has two main parts:

- **Language:** the parser and transpiler.
- **Runtime:** the code that runs Ziex apps.

## Code Contribution Policy

- All contributions are licensed under the [MIT License](../LICENSE).
- Use any tools you like. Contributions are judged by the quality of the code, not how it was made.
- Keep pull requests focused. One change per PR is easier to review.
- Run `zig build test` before opening a PR.
- Use [Conventional Commits](https://www.conventionalcommits.org) for commit messages (e.g. `fix(lsp): ...`, `feat: ...`).
- For large changes, discuss the idea on [Discord](https://ziex.dev/r/discord) or in an issue first.

## Getting Help

Stuck or have a question? Ask on [Discord](https://ziex.dev/r/discord) or open a [GitHub Issue](https://github.com/ziex-dev/ziex/issues).
