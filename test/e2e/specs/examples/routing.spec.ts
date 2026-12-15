import { test, expect } from '@playwright/test';

test.describe('Routing Example', () => {
  test('layout nav opens the dynamic product page', async ({ page }) => {
    await page.goto('/examples/routing');
    await expect(page.getByRole('heading', { level: 1, name: 'Routing' })).toBeVisible();

    const nav = page.getByRole('navigation', { name: 'Products' });
    await nav.getByRole('link', { name: 'Keyboard' }).click();
    await expect(page).toHaveURL(/\/examples\/routing\/keyboard$/);
    await expect(page.getByRole('heading', { level: 2, name: 'Keyboard' })).toBeVisible();

    // Active nav state is rendered with the route (soft nav keeps the prior layout tree).
    await page.goto('/examples/routing/keyboard');
    await expect(nav.getByRole('link', { name: 'Keyboard' })).toHaveAttribute('aria-current', 'page');
  });

  test('unknown slug renders not found', async ({ page }) => {
    test.skip(!!process.env.BASE_URL, 'static deploys only prerender known slugs');
    const res = await page.goto('/examples/routing/unknown');
    expect(res?.status()).toBe(404);
    await expect(page.getByRole('heading', { level: 2, name: 'Product not found' })).toBeVisible();
  });
});
