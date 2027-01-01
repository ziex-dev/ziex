<p align="center">
	<a href="https://ziex.dev/learn">Docs</a> ·
	<a href="https://ziex.dev/examples">Examples</a> ·
	<a href="https://ziex.dev/reference#cli">CLI</a> ·
	<a href="https://ziex.dev/r/discord">Discord</a> ·
	<a href="https://github.com/ziex-dev/ziex">GitHub</a>
</p>

# plugin-workerd

Runs Cloudflare Workers on [workerd](https://github.com/cloudflare/workerd) from
the Zig build system, without wrangler. workerd is fetched as a lazy Zig
dependency for the host.

Developed in [ziex-dev/ziex](https://github.com/ziex-dev/ziex) (`pkg/plugin-workerd`);
this repo is synced on each Ziex release for `zig fetch`.

```bash
zig fetch --save "git+https://github.com/ziex-dev/plugin-workerd#latest"
```

## Ziex apps

```zig
const workerd = @import("workerd");

const runner = workerd.addRunner(b, .{
    .config = b.path("wrangler.jsonc"),
    .esbuild = esbuild.esbuildPath(b), // from plugin-esbuild; default: node_modules or PATH
});
_ = zx.addRunner(.{
    .name = "workerd",
    .path = runner.getEmittedBin(),
    .target = "wasm32-freestanding",
});
```

```bash
zig build workerd -- serve             # release build, then serve on :3000
zig build workerd -- dev --port 4000   # zx dev: rebuild, restart and reload on change
```

`zx serve` and `zx dev` build the app as usual and start the runner in its place
(`--runner`), so their other flags work too. Both install into `zig-out`, so
don't run one beside a native `zig build dev`.

## Other Workers

```zig
const run = b.addRunArtifact(workerd.addRunner(b, .{ .config = b.path("wrangler.json") }));
run.addPassthruArgs(); // options of `workerd serve`
b.step("serve", "Serve the Worker").dependOn(&run.step);
```

`workerd.workerdPath(b)` is the workerd binary itself (null on unsupported hosts), for
its other commands, such as `workerd compile`.

## Runner

- Listens on `PORT` (default 3000) and `HOST` (default `0.0.0.0`).
- Reads `.env`, then `.env.local`, from beside the config.
- Passes `--experimental`, which workerd needs for KV, D1, R2, Queues and assets.
- Keeps their data in `.cloudflare/state/workerd`, apart from wrangler's.
- Under `zx`, prints Ziex's banner in place of workerd's `Listening on` lines.
- Under `zx dev`, exports workerd's traces to it, for the request log and the
  devtool. Set `OTEL_EXPORTER_OTLP_ENDPOINT` to send them to a collector instead.
- Under `zx dev`, also reloads when the config or `main` changes.

Supported hosts: macOS and Linux on arm64/x64, and Windows. Override the binary
with `workerd.setWorkerdPath(...)`.

Bump workerd: in `build.zig.zon`, update `.version` and the `workerd` dependency
(`zig build` prints its new hash), then run `zig build -Dsync-deps`, which updates
the `cloudflare_workerd_*` ones.

See `example/` and [Using build plugins](https://github.com/ziex-dev/ziex/blob/main/pkg/PLUGINS.md).
