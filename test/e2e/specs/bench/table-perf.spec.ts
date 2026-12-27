import { test, type Page } from '@playwright/test';
import {
  type BenchResult,
  type Framework,
  type OpSample,
  frameworksFromEnv,
  logResults,
  memory,
  settle,
  splitOp,
  trackWasmMemory,
  transferred,
  ziexAssets,
} from '../../helpers/bench';

/**
 * Table re-render: 100k rows whose text includes the input's value, so every
 * keystroke re-renders every row (site `/bench/table`).
 *
 *   cd site && zig build e2e -- table-perf
 *   cd site && TABLE_BENCH_FRAMEWORKS=ziex,react zig build e2e -- table-perf
 *
 * Env:
 *   TABLE_BENCH_FRAMEWORKS  comma list of ziex | react (default ziex)
 *   TABLE_BENCH_ITERS       measured samples (default 3)
 *   TABLE_BENCH_WARMUP      discarded warmups (default 1)
 *
 * `ready` runs from navigation until a keystroke first updates the table: SSR plus
 * hydration for Ziex, mounting for React. Each op is timed until the last row
 * shows the new text.
 */
const ITERS = Math.max(1, Number(process.env.TABLE_BENCH_ITERS ?? 3));
const WARMUP = Math.max(0, Number(process.env.TABLE_BENCH_WARMUP ?? 1));

const FRAMEWORK_CONFIG: Record<string, Framework> = {
  ziex: { path: '/bench/table', assets: ziexAssets, wasm: true },
  react: { path: '/bench/table/reactjs', assets: /\/assets\/bench\/table\/index\.js(\?|$)/, wasm: false },
};
const FRAMEWORKS = frameworksFromEnv(process.env.TABLE_BENCH_FRAMEWORKS, FRAMEWORK_CONFIG);

/** Input value after each op, starting from empty. */
const STEPS = [
  ['type 1 char', 'a'],
  ['type 2nd char', 'ab'],
  ['delete char', 'a'],
  ['clear', ''],
] as const;
const OPS = STEPS.map(([op]) => op);
type Op = (typeof STEPS)[number][0];

test.use({ video: 'off', screenshot: 'off', trace: 'off' });

test.describe('Table re-render performance', () => {
  test.describe.configure({ mode: 'serial', retries: 0, timeout: 600_000 });

  test(`100k rows: re-render on input (${FRAMEWORKS.join(', ')})`, async ({ browser, browserName }) => {
    test.skip(browserName !== 'chromium', 'CDP performance metrics are chromium-only');
    const results: Record<string, BenchResult<Op>> = {};
    for (const name of FRAMEWORKS) {
      const context = await browser.newContext();
      try {
        results[name] = await runTable(await context.newPage(), FRAMEWORK_CONFIG[name]!);
      } finally {
        await context.close();
      }
    }
    logResults('Table re-render', OPS, results, Object.fromEntries(FRAMEWORKS.map((n) => [n, FRAMEWORK_CONFIG[n]!.path])));
  });
});

async function runTable(page: Page, framework: Framework): Promise<BenchResult<Op>> {
  if (framework.wasm) await trackWasmMemory(page);
  await page.goto(framework.path, { waitUntil: 'commit' });
  const readyMs = await untilInteractive(page);
  await typeInPage(page, '');
  await settle(page);

  const cdp = await page.context().newCDPSession(page);
  await cdp.send('Performance.enable');
  const before = await memory(page, cdp);

  const samples: Record<Op, OpSample>[] = [];
  for (let i = 0; i < WARMUP + ITERS; i++) {
    const sample = {} as Record<Op, OpSample>;
    for (const [op, value] of STEPS) sample[op] = await splitOp(cdp, () => typeInPage(page, value));
    if (i >= WARMUP) samples.push(sample);
  }

  const after = await memory(page, cdp);
  return {
    samples,
    resources: {
      readyMs,
      ...(await transferred(page, framework)),
      ...after,
      growthMB: after.jsHeapMB + (after.wasmMemMB ?? 0) - (before.jsHeapMB + (before.wasmMemMB ?? 0)),
    },
  };
}

/** Ms since navigation until typing first updates the table (keeps retrying until hydrated). */
async function untilInteractive(page: Page): Promise<number> {
  return page.evaluate(async () => {
    const deadline = performance.now() + 120_000;
    while (performance.now() < deadline) {
      const input = document.querySelector('input');
      const first = document.querySelector('tbody tr td:last-child');
      if (input && first) {
        input.value = 'r';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        await new Promise((r) => setTimeout(r, 0));
        if (document.querySelector('tbody tr td:last-child')?.textContent === 'Row 0 r') return performance.now();
      }
      await new Promise((r) => setTimeout(r, 16));
    }
    throw new Error('table never became interactive');
  });
}

/** Set the input to `value` and time it until the last row shows it, plus paint. */
async function typeInPage(page: Page, value: string): Promise<number> {
  return page.evaluate(async (v) => {
    const input = document.querySelector('input')!;
    const tbody = document.querySelector('tbody')!;
    const want = `Row ${tbody.children.length - 1} ${v}`;
    const lastCell = () => tbody.lastElementChild?.lastElementChild?.textContent ?? '';
    const frames = () => new Promise<void>((r) => requestAnimationFrame(() => requestAnimationFrame(() => r())));

    await frames();
    const start = performance.now();
    input.value = v;
    input.dispatchEvent(new Event('input', { bubbles: true }));
    await new Promise<void>((resolve, reject) => {
      if (lastCell() === want) return resolve();
      const timer = setTimeout(() => {
        obs.disconnect();
        reject(new Error(`timeout waiting for "${want}", last row is "${lastCell()}"`));
      }, 60_000);
      const obs = new MutationObserver(() => {
        if (lastCell() !== want) return;
        clearTimeout(timer);
        obs.disconnect();
        resolve();
      });
      obs.observe(tbody, { childList: true, subtree: true, characterData: true });
    });
    await frames();
    return performance.now() - start;
  }, value);
}
