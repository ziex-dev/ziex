import { test, expect } from '@playwright/test';
import { skipOnRemoteStatic } from '../../../helpers/env';

test.describe('data/queue', () => {
  test.skip(skipOnRemoteStatic, 'Static deploy has no live server handlers');

  test('a job sent by a form runs after the response', async ({ page }) => {
    const name = `Ada ${Date.now()}`;
    await page.goto('/data/queue');
    await expect(page.getByRole('heading', { level: 1, name: 'Queue' })).toBeVisible();
    await page.getByRole('textbox', { name: 'Name' }).fill(name);
    await page.getByRole('button', { name: 'Sign up' }).click();

    await expect(async () => {
      await page.goto('/data/queue');
      await expect(page.getByText(`Welcomed ${name}`)).toHaveCount(1);
    }).toPass({ timeout: 20_000 });
  });
});
