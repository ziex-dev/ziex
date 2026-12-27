import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../../helpers/islands';

test.describe('client/timers', () => {
  test('Timer and Interval Functionality', async ({ page }) => {
    await page.goto('/client/timers');
    await waitForIslands(page);

    await expect(page.getByRole('button', { name: 'setTimeout (500ms)' })).toBeVisible();
    await expect(page.getByRole('button', { name: 'Start Interval (100ms)' })).toBeVisible();

    await page.getByRole('button', { name: 'setTimeout (500ms)' }).click();
    await expect(page.getByText('Status: Waiting for timeout')).toBeVisible();
    await expect(page.getByText('Status: Timeout complete')).toBeVisible();

    await page.getByRole('button', { name: 'Start Interval (100ms)' }).click();
    await expect(page.getByText(/Interval ticks: ([2-9]|\d{2,})/)).toBeVisible();

    await page.getByRole('button', { name: 'Reset' }).click();
    await expect(page.getByText('Status: Ready')).toBeVisible();
    await expect(page.getByText('Interval ticks: 0')).toBeVisible();
  });
});
