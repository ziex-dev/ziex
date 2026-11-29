<p align="center">
	<a href="https://ziex.dev/learn">Docs</a> ·
	<a href="https://ziex.dev/examples">Examples</a> ·
	<a href="https://ziex.dev/reference#cli">CLI</a> ·
	<a href="https://ziex.dev/r/discord">Discord</a> ·
	<a href="https://github.com/ziex-dev/ziex">GitHub</a>
</p>

# plugin-npm

`npm install` as a cached Zig build step. Node.js (with npm) is fetched as a
lazy Zig dependency for the host, so no separate Node/npm setup is needed.

Developed in [ziex-dev/ziex](https://github.com/ziex-dev/ziex) (`pkg/plugin-npm`);
this repo is synced on each Ziex release for `zig fetch`.

```bash
zig fetch --save "git+https://github.com/ziex-dev/plugin-npm#latest"
```

```zig
const npm = @import("npm");

const deps = npm.addInstall(b, .{
    .config = .{ .cwd = b.path("") }, // directory with package.json
});

// Anything that reads node_modules waits for the install.
deps.dependOn(&esbuild_out.run.step);

// Reuse the bundled Node.js elsewhere (null on unsupported hosts).
if (npm.nodePath(b)) |node| tailwindcss.setNodePath(node);
```

## Caching

The step reruns only when one of these changes (otherwise it is `cached`):

- `package.json`
- `package-lock.json` / `npm-shrinkwrap.json` / `.npmrc` (content, recorded after the run)
- `node_modules/.package-lock.json`, so deleting or hand-editing `node_modules` reinstalls

## Config

| Field | Default | |
|-------|---------|-|
| `cwd` | required | Directory containing `package.json` |
| `command` | `.auto` | `.auto` runs `npm ci` when `CI` is set and a lockfile exists, else `npm install` |
| `omit` | `&.{}` | `--omit=dev\|optional\|peer` |
| `ignore_scripts` | `false` | `--ignore-scripts` |
| `args` | `&.{}` | Extra npm args |

## Node.js

Bundled Node.js version is `node_version` in `build.zig` (also `.version` in
`build.zig.zon`). Supported hosts: macOS arm64/x64, Linux (glibc)
arm64/x64/ppc64le/s390x, Windows arm64/x64. Elsewhere (e.g. Alpine/musl) the
step falls back to `npm` on `PATH`. Override with `npm.setNodePath(...)` /
`npm.setNpmCliPath(...)`.

Bump Node.js: update `node_version` and `.version`, remove the `node_*`
dependencies from `build.zig.zon`, then run `zig build -Dsync-deps` and re-add
`.lazy = true` to each.

See `example/` and [Using build plugins](https://github.com/ziex-dev/ziex/blob/main/pkg/PLUGINS.md).
