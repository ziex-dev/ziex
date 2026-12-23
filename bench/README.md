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

Options: `--no-build` uses the existing images, `--build-time` times an uncached build of each
image, `--no-syscalls` skips the strace pass. The load settings are in
[`benchfig.zon`](../site/app/pages/benchfig.zon); `BENCH_RUNS`, `BENCH_WARMUP_S` and
`BENCH_DURATION_S` override them for quick trial runs. Docker needs at least 4 CPUs.

| Output | Contents |
|---|---|
| `result.csv` | Median of all rounds, per framework |
| `rounds.csv` | Every round, including CPU steal |
| `summary.md` | Result table, warnings and machine; the CI job summary |
| `syscalls.txt` | strace table per framework |
| `environment.txt` | CPU model, core topology, kernel, Docker version, commit |

## Method

Each round runs every framework once, alone, in a fresh container:

1. **Cold start**: from the container's start to the first 200 from `/ssr`, polled from an
   already running load generator.
2. **Idle memory**: RSS two seconds after that first response.
3. **Verification**: the page must contain exactly the 50 expected items.
4. **Warm-up**: unmeasured load, so JITs, pools and allocators reach a steady state.
5. **Load**: req/s, latency and CPU over a fixed duration. Peak memory is the kernel's RSS
   high-water mark (`VmHWM`) since the container started.
6. **Syscalls** (last round only): a fixed number of requests under strace.

Rounds are interleaved and each starts with a different framework, so drift of the machine
and position in the round do not favor anyone. Results are medians across rounds.

## Fairness

- **Workload**: every `/ssr` page reads `n` from the query string, builds a fixed
  50-element array filled with `n` (`@splat(n)`, `[n; 50]`, `new Array(50).fill(n)`) and
  renders the same `Item` component for each element and its index, producing
  `<div>SSR {n}-{i}</div>`.
- **Requests**: oha has no counter mode, so each request picks a random URL from a file of
  counter URLs (`10000` .. `19999`). They all have the same digit count, so all of a
  framework's responses are the same size. The size differs between frameworks (hydration
  data, markers) and is reported as `resp_bytes`.
- **Equal time, not equal requests**: with a fixed request count the fastest server would be
  measured for a fraction of a second and the slowest for many.
- **Verification**: any response other than a 200, or any connection error, in the warm-up,
  load or strace run aborts the benchmark, as does a page with wrong items.
- **No compression**: oha runs with `--disable-compression` (by default it sends
  `Accept-Encoding: gzip, ...`), and Next.js has `compress: false`, so every framework
  returns uncompressed HTML.
- **Isolation**: only one server runs at a time, on cores `0,1`; the load generator has all
  other cores. There are no healthchecks, and counters are read from the host side, so no
  probe runs on the server's cores or counts towards its CPU, memory or syscalls.
- **Builds**: Zig apps use `ReleaseFast` with `-Dcpu=baseline -Dstrip` and the LLVM backend;
  Rust apps use `--release` with `opt-level = 3`, fat LTO, `codegen-units = 1`, the default
  (baseline) target CPU, and `strip` on the server binary. Every image builds and runs on
  Debian trixie (`debian:trixie-slim`; Bun's images are trixie-based too) and targets glibc;
  the Ziex binary links no libc.
- **Production mode**: every framework runs in its production configuration and none logs
  requests.
- **Threads**: every server detects 2 CPUs and sizes itself with its framework's defaults.
  Bun runs JS on a single thread, so SolidStart and Next.js cannot use both cores for
  rendering; `cpu_us_req` compares cost per request independently of that.
- **Latency** is measured at saturation (each connection sends its next request as soon as
  the previous one completes), so it reflects throughput as well as response time.

## Comparing runs

GitHub's runners vary in CPU model, so absolute numbers of two CI runs are only comparable
when `environment.txt` shows the same CPU. "vs fastest" in the summary carries over better.

The run warns when a result deserves suspicion:

- req/s spread between rounds, `(max - min) / median`, above 10%
- load generator above 90% CPU: it, not the server, may be the limit
- more than 1% CPU stolen by other VMs on the host
