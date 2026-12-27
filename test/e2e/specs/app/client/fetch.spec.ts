import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../../helpers/islands';
import { skipOnRemoteStatic } from '../../../helpers/env';

test.describe('client/fetch', () => {
  test('start, stop, and reset progress controls', async ({ page }) => {
    test.skip(skipOnRemoteStatic, 'Wasm progress controls are not fully available on static deploy');
    await page.goto('/client/fetch');
    await waitForIslands(page);

    const start = page.getByRole('button', { name: /Start/i }).first();
    const stop = page.getByRole('button', { name: /Stop/i }).first();
    const reset = page.getByRole('button', { name: /Reset/i }).first();

    await expect(start).toBeVisible({ timeout: 15_000 });
    await expect(stop).toBeVisible();
    await expect(reset).toBeVisible();

    await start.click();
    await expect(page.getByText(/^([1-9]\d?|100)%$/)).toBeVisible();
    await stop.click();
    await expect(stop).toBeDisabled();
    await reset.click();
    await expect(page.getByText('0%', { exact: true })).toBeVisible();
  });
});
