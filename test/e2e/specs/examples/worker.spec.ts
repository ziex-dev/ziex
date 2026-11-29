import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';
import { hasOpfs } from '../../helpers/env';

test.describe('Worker Example', () => {
  // SQLite in the worker stores its database in OPFS.
  test.beforeEach(async ({ page }) => test.skip(!(await hasOpfs(page)), 'needs OPFS (unavailable in ephemeral WebKit contexts)'));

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
});
