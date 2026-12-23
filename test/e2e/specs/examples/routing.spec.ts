import { test, expect } from '@playwright/test';

test.describe('Routing Example', () => {
  test('layout nav opens the dynamic product page', async ({ page }) => {
    await page.goto('/examples/routing');
    await expect(page.getByRole('heading', { level: 1, name: 'Routing' })).toBeVisible();

    const nav = page.getByRole('navigation', { name: 'Products' });
    await nav.getByRole('link', { name: 'Keyboard' }).click();
    await expect(page).toHaveURL(/\/examples\/routing\/keyboard$/);
    await expect(page.getByRole('heading', { level: 2, name: 'Keyboard' })).toBeVisible();

    // The layout stays mounted, so the client router moves the active state.
    await expect(nav.getByRole('link', { name: 'Keyboard' })).toHaveAttribute('aria-current', 'page');
    await expect(nav.getByRole('link', { name: 'All products' })).not.toHaveAttribute('aria-current');
  });

  test('unknown slug renders not found', async ({ page }) => {
    test.skip(!!process.env.BASE_URL, 'static deploys only prerender known slugs');
    const res = await page.goto('/examples/routing/unknown');
    expect(res?.status()).toBe(404);
    await expect(page.getByRole('heading', { level: 2, name: 'Product not found' })).toBeVisible();
  });
});
