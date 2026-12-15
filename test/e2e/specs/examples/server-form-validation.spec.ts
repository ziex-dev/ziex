import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';
import { skipOnRemoteStatic } from '../../helpers/env';

test.describe('Validation Example', () => {
  test('rejects out-of-range seats and accepts a valid one', async ({ page }) => {
    test.skip(skipOnRemoteStatic, 'Static deploy has no live server form handlers');
    await page.goto('/examples/server-form-validation');
    await waitForIslands(page);

    const name = page.getByRole('textbox', { name: 'Name' });
    const seat = page.getByRole('textbox', { name: /Seat/ });
    const reserve = page.getByRole('button', { name: 'Reserve' });
    const status = page.getByRole('status');

    await seat.fill('0');
    await reserve.click();
    await expect(status).toHaveText('Seat must be a number from 1 to 100.', { timeout: 10_000 });

    await seat.fill('101');
    await reserve.click();
    await expect(status).toHaveText('Seat must be a number from 1 to 100.', { timeout: 10_000 });

    await name.fill('Grace');
    await seat.fill('7');
    await reserve.click();
    await expect(status).toHaveText('Seat 7 reserved for Grace.', { timeout: 10_000 });
  });
});
