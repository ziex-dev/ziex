// spec: specs/examples-applications.plan.md
// seed: seed.spec.ts

import { test, expect } from '../../helpers/test';


test.describe('Hydration Example', () => {
  test('Hydration Loads', async ({ page }) => {
    // 1. Navigate to /examples/hydration
    await page.goto('/examples/hydration');
    // expect: Hydration demo loads successfully.
    await expect(page).toHaveURL(/\/examples\/hydration/);
  });
});
