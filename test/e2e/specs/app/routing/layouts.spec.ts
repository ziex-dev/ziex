import { test, expect } from '@playwright/test';

test.describe('routing/layouts', () => {
  test('layouts nest from the root down to the page', async ({ page }) => {
    await page.goto('/routing/layouts/nested');
    await expect(page.locator('body > #outer > #inner > h1')).toHaveText('Nested');
  });

  test('a page passes data up to its layouts', async ({ page }) => {
    await page.goto('/routing/layouts/nested');
    await expect(page).toHaveTitle('Set by the page');
    await page.goto('/');
    await expect(page).toHaveTitle('Ziex E2E');
  });
});
