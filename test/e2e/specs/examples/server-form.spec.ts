import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';
import { skipOnRemoteStatic } from '../../helpers/env';

test.describe('Server Actions Example', () => {
  test.skip(skipOnRemoteStatic, 'Static deploy has no live server handlers');

  test('form action sets the greeting', async ({ page }) => {
    await page.goto('/examples/server-form');
    await waitForIslands(page);

    await page.getByRole('textbox', { name: 'Name' }).fill('Ada Lovelace');
    await page.getByRole('button', { name: 'Send' }).click();
    await expect(page.getByText('Hello, Ada Lovelace!')).toBeVisible({ timeout: 10_000 });
  });

  test('hydrated submit sends the handler id only in its header', async ({ page }) => {
    await page.goto('/examples/server-form');
    await waitForIslands(page);

    await page.getByRole('textbox', { name: 'Name' }).fill('Ada Lovelace');
    const submit = page.waitForRequest((req) => req.method() === 'POST' && req.headers()['handler-id'] !== undefined);
    await page.getByRole('button', { name: 'Send' }).click();
    const request = await submit;

    expect(request.headers()['handler-id']).toMatch(/^[0-9a-f]{8}-[0-9a-f]{8}$/);
    expect(request.postData()).not.toContain('__$handler-id');
  });

  test('server event handler increments the count', async ({ page }) => {
    await page.goto('/examples/server-form');
    await waitForIslands(page);

    await expect(page.getByText(/Count:\s*0/)).toBeVisible();
    await page.getByRole('button', { name: 'Increment on server' }).click();
    await expect(page.getByText(/Count:\s*1/)).toBeVisible({ timeout: 10_000 });
  });
});
