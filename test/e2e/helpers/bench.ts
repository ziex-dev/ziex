import type { CDPSession, Page } from '@playwright/test';

/** Shared bench plumbing: stats, Chrome metrics, memory/transfer, comparison tables. */

export type Stats = { median: number; min: number; max: number; mean: number; samples: number[] };

/** Wall time of one op plus Chrome's script and style/layout time spent on it. */
export type OpSample = { ms: number; script: number; layout: number };

export type Resources = {
  readyMs: number;
  jsKB: number;
  wasmKB: number;
  jsHeapMB: number;
  wasmMemMB: number | null;
  domNodes: number;
  /** JS heap + wasm memory growth from the first measured sample to the last (leak check). */
  growthMB: number;
};

/** A framework variant under test. */
export type Framework = {
  path: string;
  /** Resources that belong to it (the site also loads the Ziex runtime on React pages). */
  assets: RegExp;
  wasm: boolean;
};

/** Per-framework result: samples per op, and resource usage. */
export type BenchResult<Op extends string> = { samples: Record<Op, OpSample>[]; resources: Resources };

export const ziexAssets = /\/assets\/(_\/)?app\.[^/]*\.(m?js|wasm)(\?|$)/;

export const ms = (n: number) => Number(n.toFixed(1));

/** Comma list from `env`, each checked against `known`. */
export function frameworksFromEnv(env: string | undefined, known: Record<string, Framework>): string[] {
  const names = (env ?? 'ziex').split(',').map((f) => f.trim()).filter(Boolean);
  for (const n of names) if (!(n in known)) throw new Error(`unknown framework: ${n} (expected ${Object.keys(known).join(', ')})`);
  return names;
}

export function summarize(samples: number[]): Stats {
  const sorted = [...samples].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  const median = sorted.length % 2 === 0 ? (sorted[mid - 1]! + sorted[mid]!) / 2 : sorted[mid]!;
  return {
    median,
    min: sorted[0]!,
    max: sorted[sorted.length - 1]!,
    mean: samples.reduce((a, b) => a + b, 0) / samples.length,
    samples,
  };
}

export const median = (xs: number[]) => summarize(xs).median;

export async function settle(page: Page): Promise<void> {
  await page.evaluate(() => new Promise<void>((r) => requestAnimationFrame(() => requestAnimationFrame(() => r()))));
}

export async function metrics(cdp: CDPSession): Promise<Record<string, number>> {
  const { metrics } = await cdp.send('Performance.getMetrics');
  return Object.fromEntries(metrics.map((m) => [m.name, m.value]));
}

/** Run `op` (which returns its in-page wall time) and attribute Chrome's script/layout time to it. */
export async function splitOp(cdp: CDPSession, op: () => Promise<number>): Promise<OpSample> {
  const before = await metrics(cdp);
  const wall = await op();
  const after = await metrics(cdp);
  const delta = (k: string) => ((after[k] ?? 0) - (before[k] ?? 0)) * 1000;
  return { ms: wall, script: delta('ScriptDuration'), layout: delta('RecalcStyleDuration') + delta('LayoutDuration') };
}

/** Keep a handle on the wasm instance's memory so its size can be read later. Call before `goto`. */
export async function trackWasmMemory(page: Page): Promise<void> {
  await page.addInitScript(() => {
    const keep = <T,>(result: T): T => {
      const instance = (result as any).instance ?? result;
      for (const v of Object.values(instance?.exports ?? {})) {
        if (v instanceof WebAssembly.Memory) (window as any).__benchWasmMemory = v;
      }
      return result;
    };
    const instantiate = WebAssembly.instantiate;
    WebAssembly.instantiate = ((...args: any[]) => (instantiate as any).apply(WebAssembly, args).then(keep)) as any;
    const streaming = WebAssembly.instantiateStreaming;
    if (streaming) {
      WebAssembly.instantiateStreaming = ((...args: any[]) => (streaming as any).apply(WebAssembly, args).then(keep)) as any;
    }
  });
}

/** Post-GC JS heap, wasm linear memory and DOM node count. */
export async function memory(page: Page, cdp: CDPSession): Promise<Pick<Resources, 'jsHeapMB' | 'wasmMemMB' | 'domNodes'>> {
  await cdp.send('HeapProfiler.collectGarbage');
  const m = await metrics(cdp);
  const wasmBytes = await page.evaluate(() => (window as any).__benchWasmMemory?.buffer.byteLength ?? null);
  return {
    jsHeapMB: m.JSHeapUsedSize! / 2 ** 20,
    wasmMemMB: wasmBytes === null ? null : wasmBytes / 2 ** 20,
    domNodes: m.Nodes!,
  };
}

/** Bytes of JS and wasm the page loaded for `framework`. */
export async function transferred(page: Page, framework: Framework): Promise<{ jsKB: number; wasmKB: number }> {
  const entries = await page.evaluate(() =>
    (performance.getEntriesByType('resource') as PerformanceResourceTiming[]).map((e) => ({
      name: e.name,
      size: e.encodedBodySize || e.transferSize,
    })),
  );
  let js = 0;
  let wasm = 0;
  for (const e of entries) {
    if (!framework.assets.test(e.name)) continue;
    if (/\.wasm(\?|$)/.test(e.name)) wasm += e.size;
    else js += e.size;
  }
  return { jsKB: js / 1024, wasmKB: wasm / 1024 };
}

export function logBenchTable(title: string, rows: Record<string, Stats>): void {
  console.log(`\n${title}`);
  console.table(
    Object.fromEntries(
      Object.entries(rows).map(([op, s]) => [
        op,
        { median: ms(s.median), min: ms(s.min), max: ms(s.max), mean: ms(s.mean), samples: s.samples.map(ms).join(', ') },
      ]),
    ),
  );
}

/** Stats per op (plus TOTAL), the script/layout split, comparison and resource tables. */
export function logResults<Op extends string>(
  title: string,
  ops: readonly Op[],
  results: Record<string, BenchResult<Op>>,
  paths: Record<string, string>,
): void {
  const total = (s: Record<Op, OpSample>) => ops.reduce((sum, op) => sum + s[op].ms, 0);
  for (const [name, r] of Object.entries(results)) {
    logBenchTable(`${title}: ${name} @ ${paths[name]} (${r.samples.length} samples)`, {
      ...Object.fromEntries(ops.map((op) => [op, summarize(r.samples.map((s) => s[op].ms))])),
      TOTAL: summarize(r.samples.map(total)),
    });
    console.log(`${name}: median ms per op, split by Chrome's own accounting`);
    console.table(
      Object.fromEntries(
        ops.map((op) => [
          op,
          {
            total: ms(median(r.samples.map((s) => s[op].ms))),
            script: ms(median(r.samples.map((s) => s[op].script))),
            'style+layout': ms(median(r.samples.map((s) => s[op].layout))),
          },
        ]),
      ),
    );
  }

  const names = Object.keys(results);
  if (names.length > 1) {
    const base = names[0]!;
    const opMedian = (r: BenchResult<Op>, op: Op | 'TOTAL') =>
      median(r.samples.map((s) => (op === 'TOTAL' ? total(s) : s[op].ms)));
    console.log(`\nComparison (median ms; ratio is vs ${base}, >1× means ${base} is faster)`);
    console.table(
      Object.fromEntries(
        [...ops, 'TOTAL' as const].map((op) => {
          const baseMs = opMedian(results[base]!, op);
          const row: Record<string, string | number> = {};
          for (const name of names) {
            const v = opMedian(results[name]!, op);
            row[name] = ms(v);
            if (name !== base) row[`${name} ÷ ${base}`] = `${(v / baseMs).toFixed(2)}×`;
          }
          return [op, row];
        }),
      ),
    );
  }

  const fmt = (n: number | null, unit: string) => (n === null || n === 0 ? '-' : `${n.toFixed(1)} ${unit}`);
  const rows: Record<string, (r: Resources) => string> = {
    'ready (load → interactive)': (r) => fmt(r.readyMs, 'ms'),
    'JS transferred': (r) => fmt(r.jsKB, 'KB'),
    'wasm transferred': (r) => fmt(r.wasmKB, 'KB'),
    'JS heap (post-GC)': (r) => fmt(r.jsHeapMB, 'MB'),
    'wasm memory': (r) => fmt(r.wasmMemMB, 'MB'),
    'DOM nodes': (r) => String(r.domNodes),
    'memory growth over samples': (r) => `${r.growthMB.toFixed(1)} MB`,
  };
  console.log('\nResources (transfer sizes are as served; dev builds are uncompressed)');
  console.table(
    Object.fromEntries(
      Object.entries(rows).map(([label, f]) => [label, Object.fromEntries(Object.entries(results).map(([n, r]) => [n, f(r.resources)]))]),
    ),
  );
}
