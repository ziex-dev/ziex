import { test, expect, type Page } from '@playwright/test';
import { csrBenchPath } from '../../helpers/env';
import { waitForIslands } from '../../helpers/islands';
import {
  type BenchResult,
  type Framework,
  type OpSample,
  type Stats,
  frameworksFromEnv,
  logBenchTable,
  logResults,
  memory,
  settle,
  splitOp,
  summarize,
  trackWasmMemory,
  transferred,
  ziexAssets,
} from '../../helpers/bench';

/**
 * Stable CSR DOM timings (median of a few in-page samples), optionally against React.
 *
 *   E2E_SUITE=site npx playwright test --config e2e/playwright.config.ts specs/bench/csr-perf.spec.ts --workers=1 --retries=0
 *   cd site && CSR_BENCH_FRAMEWORKS=ziex,react,react-memo zig build e2e -- csr-
 *
 * Env:
 *   CSR_BENCH             use dedicated bench server + `/` (else site `/bench`)
 *   CSR_BENCH_FRAMEWORKS  comma list of ziex | react | react-memo (default ziex)
 *   CSR_BENCH_ITERS       measured samples (default 3)
 *   CSR_BENCH_WARMUP      discarded warmups (default 1)
 *   CSR_BENCH_FULL=1      also run per-op 10k tests (slower)
 *
 * `react` re-renders every row like Ziex; `react-memo` wraps Row in React.memo as
 * the official js-framework-benchmark entry does. React pages live on the site only,
 * where the (idle) Ziex runtime loads too; resources are attributed per framework.
 */
const ITERS = Math.max(1, Number(process.env.CSR_BENCH_ITERS ?? 3));
const WARMUP = Math.max(0, Number(process.env.CSR_BENCH_WARMUP ?? 1));
const FULL = !!process.env.CSR_BENCH_FULL;

const reactAssets = /\/assets\/bench\/react\.js(\?|$)/;
const FRAMEWORK_CONFIG: Record<string, Framework> = {
  ziex: { path: csrBenchPath, assets: ziexAssets, wasm: true },
  react: { path: '/bench/react', assets: reactAssets, wasm: false },
  'react-memo': { path: '/bench/react?memo', assets: reactAssets, wasm: false },
};
const FRAMEWORKS = frameworksFromEnv(process.env.CSR_BENCH_FRAMEWORKS, FRAMEWORK_CONFIG);

const OPS = ['create 10k', 'update 10k', 'append 1k', 'swap', 'clear'] as const;
type Op = (typeof OPS)[number];

test.use({ video: 'off', screenshot: 'off', trace: 'off' });

test.describe('CSR performance (stable)', () => {
  test.describe.configure({ mode: 'serial', retries: 0, timeout: 600_000 });

  test(`stress: 10k → update → append → swap → clear (${FRAMEWORKS.join(', ')})`, async ({ browser, browserName }) => {
    test.skip(browserName !== 'chromium', 'CDP performance metrics are chromium-only');
    const results: Record<string, BenchResult<Op>> = {};
    for (const name of FRAMEWORKS) {
      // Fresh context per framework: no shared heap, cache or JIT state.
      const context = await browser.newContext();
      try {
        results[name] = await runPipeline(await context.newPage(), FRAMEWORK_CONFIG[name]!);
      } finally {
        await context.close();
      }
    }
    logResults('CSR stress pipeline', OPS, results, Object.fromEntries(FRAMEWORKS.map((n) => [n, FRAMEWORK_CONFIG[n]!.path])));

    const ziex = results.ziex;
    if (ziex) expect(summarize(ziex.samples.map((s) => OPS.reduce((t, op) => t + s[op].ms, 0))).median).toBeLessThan(12_000);
  });
});

test.describe('CSR performance per op (ziex)', () => {
  test.describe.configure({ mode: 'serial', retries: 0, timeout: 300_000 });

  test.beforeEach(async ({ page }) => {
    await openBench(page, csrBenchPath);
  });

  if (FULL) {
    test('create 10,000 rows', async ({ page }) => {
      const stats = await measureOp(page, {
        warmup: WARMUP,
        iters: ITERS,
        prepare: async () => {
          await clickUntil(page, '#clear', () => inPageRowCount(page, 0));
          await settle(page);
        },
        run: () => timedInPage(page, '#runlots', { rows: 10_000 }, 60_000),
      });
      logBenchTable(`CSR create 10k @ ${csrBenchPath}`, { 'create 10k': stats });
      expect(stats.median).toBeLessThan(5_000);
    });

    test('update every 10th row (10k)', async ({ page }) => {
      const stats = await measureOp(page, {
        warmup: WARMUP,
        iters: ITERS,
        prepare: async () => {
          await clickUntil(page, '#clear', () => inPageRowCount(page, 0));
          await clickUntil(page, '#runlots', () => inPageRowCount(page, 10_000), 60_000);
          await settle(page);
        },
        run: () => timedInPage(page, '#update', { labelIncludes: '!!!' }, 60_000),
      });
      logBenchTable(`CSR update 10k @ ${csrBenchPath}`, { 'update 10k': stats });
      expect(stats.median).toBeLessThan(2_000);
    });

    test('append 1,000 onto 10,000', async ({ page }) => {
      const stats = await measureOp(page, {
        warmup: WARMUP,
        iters: ITERS,
        prepare: async () => {
          await clickUntil(page, '#clear', () => inPageRowCount(page, 0));
          await clickUntil(page, '#runlots', () => inPageRowCount(page, 10_000), 60_000);
          await settle(page);
        },
        run: () => timedInPage(page, '#add', { rows: 11_000 }, 60_000),
      });
      logBenchTable(`CSR append 1k→10k @ ${csrBenchPath}`, { 'append 1k': stats });
      expect(stats.median).toBeLessThan(1_000);
    });

    test('swap rows (10k)', async ({ page }) => {
      const stats = await measureOp(page, {
        warmup: WARMUP,
        iters: ITERS,
        prepare: async () => {
          await clickUntil(page, '#clear', () => inPageRowCount(page, 0));
          await clickUntil(page, '#runlots', () => inPageRowCount(page, 10_000), 60_000);
          await settle(page);
        },
        run: () => timedInPage(page, '#swaprows', { swapRowIdChanged: true }, 60_000),
      });
      logBenchTable(`CSR swap 10k @ ${csrBenchPath}`, { swap: stats });
      expect(stats.median).toBeLessThan(2_000);
    });

    test('clear rows (10k)', async ({ page }) => {
      const stats = await measureOp(page, {
        warmup: WARMUP,
        iters: ITERS,
        prepare: async () => {
          await clickUntil(page, '#runlots', () => inPageRowCount(page, 10_000), 60_000);
          await settle(page);
        },
        run: () => timedInPage(page, '#clear', { rows: 0 }, 60_000),
      });
      logBenchTable(`CSR clear 10k @ ${csrBenchPath}`, { clear: stats });
      expect(stats.median).toBeLessThan(2_000);
    });
  }
});

async function runPipeline(page: Page, framework: Framework): Promise<BenchResult<Op>> {
  if (framework.wasm) await trackWasmMemory(page);
  const t0 = Date.now();
  await openBench(page, framework.path);
  const readyMs = Date.now() - t0;

  const cdp = await page.context().newCDPSession(page);
  await cdp.send('Performance.enable');
  const op = (selector: string, ready: ReadySpec): Promise<OpSample> =>
    splitOp(cdp, () => timedInPage(page, selector, ready, 60_000));

  const samples: Record<Op, OpSample>[] = [];
  const memAfter: number[] = [];
  let atTenK: Awaited<ReturnType<typeof memory>> | null = null;

  for (let i = 0; i < WARMUP + ITERS; i++) {
    await clickUntil(page, '#clear', () => inPageRowCount(page, 0));
    await settle(page);

    const measured = i >= WARMUP;
    const create = await op('#runlots', { rows: 10_000 });
    if (measured && !atTenK) atTenK = await memory(page, cdp);
    const update = await op('#update', { labelIncludes: '!!!' });
    const append = await op('#add', { rows: 11_000 });
    const swap = await op('#swaprows', { swapRowIdChanged: true });
    const clear = await op('#clear', { rows: 0 });
    if (!measured) continue;

    samples.push({ 'create 10k': create, 'update 10k': update, 'append 1k': append, swap, clear });
    const m = await memory(page, cdp);
    memAfter.push(m.jsHeapMB + (m.wasmMemMB ?? 0));
  }

  return {
    samples,
    resources: {
      readyMs,
      ...(await transferred(page, framework)),
      ...atTenK!,
      growthMB: memAfter[memAfter.length - 1]! - memAfter[0]!,
    },
  };
}

async function openBench(page: Page, path: string): Promise<void> {
  await page.goto(path, { waitUntil: 'domcontentloaded' });
  await expect(page.getByRole('heading', { name: /Client-Side keyed/i })).toBeVisible({ timeout: 30_000 });
  await expect(page.locator('#runlots')).toBeVisible();
  await waitForIslands(page);
  await settle(page);
}

type ReadySpec = {
  rows?: number;
  labelIncludes?: string;
  swapRowIdChanged?: boolean;
};


async function measureOp(
  page: Page,
  opts: {
    warmup: number;
    iters: number;
    prepare: () => Promise<void>;
    run: () => Promise<number>;
  },
): Promise<Stats> {
  const samples: number[] = [];
  for (let i = 0; i < opts.warmup + opts.iters; i++) {
    await opts.prepare();
    const ms = await opts.run();
    if (i >= opts.warmup) samples.push(ms);
  }
  return summarize(samples);
}

/** Time a click entirely in-page (no Playwright poll round-trips in the timer). */
async function timedInPage(page: Page, selector: string, ready: ReadySpec, timeoutMs = 30_000): Promise<number> {
  return page.evaluate(
    async ({ selector: sel, ready: spec, timeoutMs: limit }) => {
      const btn = document.querySelector(sel);
      if (!(btn instanceof HTMLElement)) throw new Error(`missing ${sel}`);

      const tbody = document.querySelector('tbody');
      if (!tbody) throw new Error('missing tbody');

      const rowId = (): string | null => {
        const cell = tbody.querySelector('tr:nth-child(2) > td.col-md-1');
        return cell?.textContent ?? null;
      };
      const firstLabel = (): string =>
        tbody.querySelector('tr td.col-md-4 a')?.textContent ?? '';

      const beforeId = spec.swapRowIdChanged ? rowId() : null;
      const done = (): boolean => {
        if (spec.rows !== undefined) return tbody.querySelectorAll('tr').length === spec.rows;
        if (spec.labelIncludes !== undefined) return firstLabel().includes(spec.labelIncludes);
        if (spec.swapRowIdChanged) return rowId() !== beforeId;
        return false;
      };

      await new Promise<void>((r) => requestAnimationFrame(() => requestAnimationFrame(() => r())));

      const start = performance.now();
      btn.click();

      await new Promise<void>((resolve, reject) => {
        if (done()) {
          resolve();
          return;
        }
        const timer = window.setTimeout(() => {
          obs.disconnect();
          reject(new Error(`timeout waiting after ${sel}`));
        }, limit);
        const obs = new MutationObserver(() => {
          if (!done()) return;
          window.clearTimeout(timer);
          obs.disconnect();
          resolve();
        });
        obs.observe(tbody, { childList: true, subtree: true, characterData: true, attributes: true });
      });

      await new Promise<void>((r) => requestAnimationFrame(() => requestAnimationFrame(() => r())));
      return performance.now() - start;
    },
    { selector, ready, timeoutMs },
  );
}

async function clickUntil(
  page: Page,
  selector: string,
  ready: () => Promise<boolean>,
  timeout = 30_000,
): Promise<void> {
  if (await ready()) return;
  await page.locator(selector).click();
  await expect.poll(ready, { timeout }).toBeTruthy();
}

async function inPageRowCount(page: Page, n: number): Promise<boolean> {
  return page.evaluate((want) => document.querySelectorAll('tbody tr').length === want, n);
}


