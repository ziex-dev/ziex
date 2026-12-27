import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../../helpers/islands';

test.describe('actions/pending', () => {
  test('a form is pending until the server answers, then resets', async ({ page }) => {
    await page.goto('/actions/pending');
    await waitForIslands(page);

    let release!: () => void;
    const released = new Promise<void>((resolve) => (release = resolve));
    await page.route('**/actions/pending', async (route) => {
      if (route.request().method() === 'POST') await released;
      await route.continue();
    });

    const title = page.getByRole('textbox', { name: 'Title' });
    await title.fill('Write tests');
    await page.getByRole('button', { name: 'Add' }).click();
    await expect(page.getByRole('button', { name: 'Adding' })).toBeDisabled();

    release();
    await expect(page.getByText('Saved')).toBeVisible();
    await expect(page.getByRole('button', { name: 'Add', exact: true })).toBeEnabled();
    await expect(title).toHaveValue('');
  });
});
