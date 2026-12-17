import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';

test.describe('Client Action Example', () => {
  test('form action reads fields and updates state in the browser', async ({ page }) => {
    await page.goto('/examples/client-action');
    await waitForIslands(page);

    const message = page.getByRole('textbox', { name: 'Message' });
    await expect(message).toHaveValue('hello');
    await expect(page.getByText(/Sent:\s*0/)).toBeVisible();

    await message.fill('from-e2e');
    await page.getByRole('button', { name: 'Send' }).click();
    await expect(page.getByText(/Sent:\s*1/)).toBeVisible();
    await expect(page.getByText(/Last message:\s*from-e2e/)).toBeVisible();

    await page.getByRole('button', { name: 'Send' }).click();
    await expect(page.getByText(/Sent:\s*2/)).toBeVisible();
  });
});
