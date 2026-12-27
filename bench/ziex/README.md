## Ziex Benchmarks

#### workerd

```bash
zig build workerd -- serve # release build on :3000
zig build workerd -- dev   # rebuild and reload on change
```

#### JS Framework Benchmark

```bash
# Build
zig build --release=fast

# Export
zig build zx -- build --static -o /Users/nurulhudaapon/Projects/nurulhudaapon/js-framework-benchmark/frameworks/keyed/ziex
```