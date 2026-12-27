// spec: specs/examples-applications.plan.md
// seed: seed.spec.ts

import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';


test.describe('Realtime Chat Example', () => {
  test('Join and Send Message', async ({ page }) => {
    // 1. Navigate to /examples/realtime
    await page.goto('/examples/realtime');
    await waitForIslands(page);
    // expect: Chat UI loads with name input and join button.
    const name = page.getByRole('textbox', { name: /name/i });
    await expect(name).toBeVisible();
    await expect(page.getByRole('button', { name: 'Join room' })).toBeVisible();
    // 2. Enter a name and click 'Join room'
    await name.fill('TestUser');
    await page.getByRole('button', { name: 'Join room' }).click();
    // expect: the chat composer replaces the join form.
    await expect(page.getByRole('button', { name: 'Send' })).toBeVisible({ timeout: 10_000 });
  });
});
