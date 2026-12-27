import { test, expect } from '@playwright/test';

test.describe('routing/params', () => {
  test('path params parse to a type, query params are read by name', async ({ page }) => {
    await page.goto('/routing/params/41?tab=files');
    await expect(page.getByText('Next id: 42')).toBeVisible();
    await expect(page.getByText('Tab: files')).toBeVisible();
  });

  test('a param that does not parse is null', async ({ page }) => {
    await page.goto('/routing/params/abc');
    await expect(page.getByText('Not a number')).toBeVisible();
    await expect(page.getByText('Tab: none')).toBeVisible();
  });

  test('a catch-all matches any depth, and a static route wins over it', async ({ page }) => {
    for (const path of ['/routing/catch-all/a', '/routing/catch-all/a/b/c']) {
      await page.goto(path);
      await expect(page.getByRole('heading', { level: 1 })).toHaveText(`Catch-all ${path}`);
    }
    await page.goto('/routing/catch-all/static');
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Static');
  });
});
