import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';
import { skipOnRemoteStatic } from '../../helpers/env';

test.describe('Server Form Example', () => {
  test('login form submit updates greeting message', async ({ page }) => {
    test.skip(skipOnRemoteStatic, 'Static deploy has no live server form handlers');
    await page.goto('/examples/server-form');
    await waitForIslands(page);

    await expect(page.getByText('Please log in')).toBeVisible();
    await page.getByPlaceholder('Enter name').fill('Ada Lovelace');
    await page.getByPlaceholder('Enter ID').fill('42');
    await page.getByRole('button', { name: 'Submit' }).click();

    await expect(page.getByText('Hello, Ada Lovelace!')).toBeVisible({ timeout: 10_000 });
  });

  test('hydrated submit sends the handler id only in its header', async ({ page }) => {
    test.skip(skipOnRemoteStatic, 'Static deploy has no live server form handlers');
    await page.goto('/examples/server-form');
    await waitForIslands(page);

    await page.getByPlaceholder('Enter name').fill('Ada Lovelace');
    await page.getByPlaceholder('Enter ID').fill('42');
    const submit = page.waitForRequest((req) => req.method() === 'POST' && req.headers()['handler-id'] !== undefined);
    await page.getByRole('button', { name: 'Submit' }).click();
    const request = await submit;

    expect(request.headers()['handler-id']).toMatch(/^[0-9a-f]{8}-[0-9a-f]{8}$/);
    expect(request.postData()).not.toContain('__$handler-id');
  });

  test('server event click increments counter button', async ({ page }) => {
    test.skip(skipOnRemoteStatic, 'Static deploy has no live server event handlers');
    await page.goto('/examples/server-form');
    await waitForIslands(page);
    
    const button = page.getByRole('button', { name: /Click Me \d+/ });
    await expect(button).toHaveText(/Click Me 1/);
    await button.click();
    await expect(button).toHaveText(/Click Me 2/, { timeout: 10_000 });
  });
});
