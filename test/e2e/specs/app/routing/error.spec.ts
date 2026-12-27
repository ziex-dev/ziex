import { test, expect } from '@playwright/test';
import { isEdgeRuntime } from '../../../helpers/env';

test.describe('routing/error', () => {
  for (const [path, name] of [
    ['page', 'PageFailed'],
    ['component', 'ComponentFailed'],
  ] as const) {
    test(`an error from a ${path} renders the closest error.zx`, async ({ page }) => {
      const res = await page.goto(`/routing/error/from-${path}`);
      // Edge sends the status before it renders components.
      expect(res?.status()).toBe(path === 'component' && isEdgeRuntime ? 200 : 500);
      await expect(page.getByRole('heading', { level: 1 })).toHaveText(`Caught ${name}`);
    });
  }
});
