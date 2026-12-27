import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../../helpers/islands';

test.describe('routing/proxy-state', () => {
  test('login unlocks protected page content', async ({ page }) => {
    await page.goto('/routing/proxy-state');
    await waitForIslands(page);

    await expect(page.getByRole('textbox', { name: /Username/ })).toBeVisible();
    await page.getByRole('textbox', { name: /Username/ }).fill('E2EUser');
    await page.getByRole('button', { name: 'Login' }).click();

    const protectedLink = page.getByRole('link', { name: /the protected page/ });
    await expect(protectedLink).toBeVisible({ timeout: 10_000 });
    await protectedLink.click();

    await expect(page).toHaveURL(/\/routing\/proxy-state\/protected/);
    await expect(page.getByRole('heading', { level: 1, name: 'Protected Page' })).toBeVisible({ timeout: 10_000 });
  });

  test('the proxy redirects to sign in without a session', async ({ page }) => {
    await page.goto('/routing/proxy-state/protected');
    await expect(page.getByRole('alert')).toContainText('Sign in to view');
    await expect(page.getByRole('heading', { level: 1, name: 'Auth' })).toBeVisible();
  });
});
