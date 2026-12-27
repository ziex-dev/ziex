import { test, expect } from '@playwright/test';

test.describe('rendering/control-flow', () => {
  test('renders conditionals, loops, components and switches', async ({ page }) => {
    await page.goto('/rendering/control-flow');
    await expect(page.getByText(/Hello,\s*Ziex\s*Dev!/i)).toBeVisible();
    await expect(page.getByRole('heading', { name: 'Loading...' })).toBeVisible();
    await expect(page.getByRole('heading', { name: 'John' })).toBeVisible();
    await expect(page.getByRole('heading', { name: 'Jane' })).toBeVisible();
    await expect(page.getByText('Member', { exact: true })).toBeVisible();
  });
});
