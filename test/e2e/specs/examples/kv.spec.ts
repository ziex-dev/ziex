import { test, expect } from '@playwright/test';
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

  test('browser clicks persist across reloads', async ({ page }) => {
    await page.goto('/examples/kv');
    await waitForIslands(page);
    const clicks = page.getByText(/Clicks:\s*\d+/);
    const read = async () => Number((await clicks.innerText()).replace(/\D/g, ''));

    await expect(clicks).toBeVisible();
    const first = await read();
    await page.getByRole('button', { name: 'Count a click' }).click();
    await expect.poll(read).toBe(first + 1);

    await page.reload();
    await waitForIslands(page);
    await expect.poll(read).toBe(first + 1);
  });
});
