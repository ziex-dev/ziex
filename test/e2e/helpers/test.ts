import { test as base, type Page } from '@playwright/test';

export * from '@playwright/test';

// Islands mount by replacing the server HTML, so input before then is lost.
// Pages with client wasm set `data-zx-ready` on <html> once mounted.
export async function waitForMount(page: Page): Promise<void> {
  await page.waitForFunction(
    () => !document.getElementById('__$wasmlink') || document.documentElement.hasAttribute('data-zx-ready'),
    undefined,
    { timeout: 30_000 },
  );
}

/** `test` whose `page.goto`/`page.reload` resolve only once the page's islands are interactive. */
export const test = base.extend({
  page: async ({ page }, use) => {
    const goto = page.goto.bind(page);
    const reload = page.reload.bind(page);
    page.goto = async (...args) => {
      const res = await goto(...args);
      await waitForMount(page);
      return res;
    };
    page.reload = async (...args) => {
      const res = await reload(...args);
      await waitForMount(page);
      return res;
    };
    await use(page);
  },
});
