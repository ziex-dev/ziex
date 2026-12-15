import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';

test.describe('Events Example', () => {
  test('typed handlers log pointer, keyboard, input and submit events', async ({ page }) => {
    await page.goto('/examples/event');
    await waitForIslands(page);
    await expect(page.getByRole('heading', { level: 1, name: 'Events' })).toBeVisible();

    const log = page.locator('pre');
    await page.getByRole('button', { name: 'Click me' }).click();
    await expect(log).toContainText('click');

    await page.getByPlaceholder('Type here').pressSequentially('ab');
    await expect(log).toContainText('keydown  key "b"');
    await expect(log).toContainText('data "b"');

    await page.getByRole('button', { name: 'Submit form' }).click();
    await expect(log).toContainText('submit');
    await expect(page).toHaveURL(/\/examples\/event$/);
  });
});
