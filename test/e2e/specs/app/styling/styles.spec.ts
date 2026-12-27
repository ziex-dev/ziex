import { test, expect } from '@playwright/test';

test.describe('styling', () => {
  test.beforeEach(async ({ page }) => {
    await page.goto('/styling');
  });

  test('style.zig is served and linked, with hover and nested rules', async ({ page }) => {
    const card = page.getByRole('article');
    await expect(card).toHaveCSS('padding-top', '16px');
    await expect(card.getByRole('heading')).toHaveCSS('margin-top', '0px');
    await card.hover();
    await expect(card).toHaveCSS('padding-top', '20px');
  });

  test('inline styles merge a zx.Style with a computed property', async ({ page }) => {
    const bar = page.locator('#bar');
    await expect(bar).toHaveCSS('height', '8px');
    expect(await bar.evaluate((el) => (el as HTMLElement).style.width)).toBe('40%');
  });
});
