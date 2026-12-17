import { test, expect, type Page } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';
import { skipOnRemoteStatic } from '../../helpers/env';

test.describe('KV Example', () => {
  test('server visit count increments across reloads', async ({ page }) => {
    test.skip(skipOnRemoteStatic, 'Static deploy cannot persist KV writes across reloads');
    await page.goto('/examples/kv');
    await waitForIslands(page);
    const visits = page.getByText(/Visit count:\s*\d+/);
    const read = async () => Number((await visits.innerText()).replace(/\D/g, ''));

    const first = await read();
    await page.reload();
    await waitForIslands(page);
    expect(await read()).toBeGreaterThan(first);
  });

  test('browser clicks persist across reloads', async ({ page, context }) => {
    await page.goto('/examples/kv');
    await waitForIslands(page);
    const count = (p: Page) => async () => Number((await p.getByText(/Clicks:\s*\d+/).innerText()).replace(/\D/g, ''));

    await expect(page.getByText(/Clicks:\s*\d+/)).toBeVisible();
    const first = await count(page)();
    await page.getByRole('button', { name: 'Count a click' }).click();
    await expect.poll(count(page)).toBe(first + 1);

    // Browser kv writes finish in the background, after the count updates, and unloading the page
    // can drop one still in flight. Read it back from a second tab while this one stays open.
    const other = await context.newPage();
    await expect(async () => {
      await other.goto('/examples/kv');
      await waitForIslands(other);
      await expect(other.getByText(/Clicks:\s*\d+/)).toBeVisible();
      expect(await count(other)()).toBe(first + 1);
    }).toPass();

    await page.reload();
    await waitForIslands(page);
    await expect.poll(count(page)).toBe(first + 1);
  });
});
