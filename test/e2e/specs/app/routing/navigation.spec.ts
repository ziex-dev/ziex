import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../../helpers/islands';

test.describe('routing/navigation', () => {
  test('segment navigation swaps the page and keeps the layout mounted', async ({ page }) => {
    await page.goto('/routing/navigation');
    await waitForIslands(page);
    await page.getByRole('button', { name: 'Clicks: 0' }).click();
    await expect(page.getByRole('button', { name: 'Clicks: 1' })).toBeVisible();

    await page.getByRole('link', { name: 'Second' }).click();
    await expect(page).toHaveURL(/\/routing\/navigation\/second$/);
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Second page');
    await expect(page.getByRole('button', { name: 'Clicks: 1' })).toBeVisible();

    await page.goBack();
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('First page');
    await expect(page).toHaveURL(/\/routing\/navigation$/);
  });
});
