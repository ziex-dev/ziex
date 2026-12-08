# Benchmark

Compares SSR performance of web frameworks inside Docker containers.

## Prerequisites

- Docker

## Usage

Clone the repository and run the benchmark script:

```bash
cd bench

# all frameworks
bash run.sh

# specific framework (e.g., Ziex)
bash run.sh ziex
```

Results are written to `result.csv`. A separate pass under strace counts syscalls per
request (`--no-syscalls` skips it); full per-framework tables go to `syscalls.txt`.
## Fairness

- **Workload**: every `/ssr` page reads `n` from the query string, builds a fixed
  50-element array filled with `n` (`@splat(n)`, `[n; 50]`, `new Array(50).fill(n)`) and
  renders the same `Item` component for each element and its index, producing
  `<div>SSR {n}-{i}</div>`.
- **Requests**: oha has no counter mode, so each request picks a random URL from a file of
  counter URLs (`--urls-from-file`). The counters all have the same digit count (`10000` ..
  `12999` for 3000 requests), so all of a framework's responses are the same size.
- **Verification**: before benchmarking, `oha --debug` fetches `/ssr?n=<counter>` and the
  page must contain all 50 items `SSR <n>-0` .. `SSR <n>-49` (hydration comment markers
  are ignored). Every run must return exactly `<requests>` 200 responses with no errors.
  Either failure aborts the benchmark.
- **No compression**: oha runs with `--disable-compression` (by default it sends
  `Accept-Encoding: gzip, ...`), and Next.js has `compress: false`, so every framework
  returns uncompressed HTML.
- **Builds**: Zig apps use `ReleaseFast` with `-Dcpu=baseline -Dstrip`; Rust apps use
  `--release` with `opt-level = 3`, fat LTO, `codegen-units = 1`, the default (baseline)
  target CPU, and `strip` on the server binary. Both are fully stripped, whole-program
  optimized builds. Every image builds and runs on Debian trixie (`debian:trixie-slim`;
  Bun's images are trixie-based too).
- **Threads**: every server is pinned to cores `0,1` and sizes its pool from the CPU count
  it detects (2): Ziex and Jetzig use 1 worker with 2 handler threads, and Leptos (Axum) and
  Dioxus run on Tokio with 2 worker threads. Bun runs JS on a single thread.
