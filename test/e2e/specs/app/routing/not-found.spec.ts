import { test, expect } from '@playwright/test';

test.describe('routing/not-found', () => {
  test('an unmatched path answers 404 with the root page', async ({ page }) => {
    const res = await page.goto('/does-not-exist');
    expect(res?.status()).toBe(404);
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('404 - Page Not Found');
  });

  test('the closest notfound.zx wins', async ({ page }) => {
    const res = await page.goto('/routing/not-found/missing');
    expect(res?.status()).toBe(404);
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Nothing in this section');
  });
});
