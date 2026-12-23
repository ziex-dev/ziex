import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';

test.describe('Worker Example', () => {
  test('adding a note runs SQLite in a Web Worker', async ({ page }) => {
    await page.goto('/examples/worker');
    await waitForIslands(page);
    const total = page.getByText(/Notes stored:\s*\d+/);
    await expect(total).toBeVisible();

    const read = async () => Number((await total.innerText()).replace(/\D/g, ''));
    await page.getByRole('button', { name: 'Add note' }).click();
    // Persists in OPFS, so the count keeps growing across runs.
    await expect.poll(read).toBeGreaterThan(0);
    const first = await read();

    await page.getByRole('button', { name: 'Add note' }).click();
    await expect.poll(read).toBe(first + 1);
  });

  test('two tabs share the worker that holds the database', async ({ context, browserName }) => {
    const open = async () => {
      const page = await context.newPage();
      await page.goto('/examples/worker');
      await waitForIslands(page);
      return page;
    };
    const count = async (page: import('@playwright/test').Page) => {
      const total = page.getByText(/Notes stored:\s*\d+/);
      return Number((await total.innerText()).replace(/\D/g, ''));
    };
    const add = (page: import('@playwright/test').Page) => page.getByRole('button', { name: 'Add note' }).click();
    const noError = (page: import('@playwright/test').Page) => expect(page.locator('.example-error')).toHaveCount(0);

    const first = await open();
    const second = await open();

    await add(first);
    await expect.poll(() => count(first)).toBeGreaterThan(0);
    const before = await count(first);

    // The second tab can't open the database itself; its call runs in the first tab's worker.
    await add(second);
    await expect.poll(() => count(second)).toBe(before + 1);
    await noError(second);

    // Closing the first tab hands the worker to the second.
    await first.close();
    await add(second);
    // Playwright's WebKit has no writable OPFS, so there the new worker starts with an empty database.
    await expect.poll(() => count(second)).toBe(browserName === 'webkit' ? 1 : before + 2);
    await noError(second);
  });
});
