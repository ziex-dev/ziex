// spec: specs/examples-applications.plan.md
// seed: seed.spec.ts

import { test, expect } from '../../helpers/test';


test.skip('React Integration Example', () => {
  test('Increment and Decrement Visit Count', async ({ page }) => {
    // 1. Navigate to /examples/react
    await page.goto('/examples/react');
    // expect: Page loads with Increment and Decrement buttons and visit count.
    await expect(page.getByRole('button', { name: 'Increment' })).toBeVisible();
    await expect(page.getByRole('button', { name: 'Decrement' })).toBeVisible();
    // 2. Click 'Increment'
    await page.getByRole('button', { name: 'Increment' }).click();
    // 3. Click 'Decrement'
    await page.getByRole('button', { name: 'Decrement' }).click();
    // Optionally, assert visit count changes
  });
});
