import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';

test.describe('Hydration Example', () => {
  test('hydrates typed props and updates client state', async ({ page }) => {
    await page.goto('/examples/hydration');
    await waitForIslands(page);

    await expect(page.getByRole('heading', { name: 'Hydration', exact: true })).toBeVisible();
    await expect(page.getByText('Initial prop: 1')).toBeVisible({ timeout: 15_000 });
    await expect(page.getByText('Enabled: true')).toBeVisible();
    await expect(page.getByText('Metadata: server v1')).toBeVisible();

    await page.getByRole('button', { name: 'Count: 1' }).click();
    await expect(page.getByRole('button', { name: 'Count: 2' })).toBeVisible();
  });

  test('starts from the visit count the server renders', async ({ page }) => {
    await page.goto('/examples/hydration');
    await expect(page.getByText('Initial prop: 1')).toBeVisible();
    await page.reload();
    await waitForIslands(page);
    await expect(page.getByText('Initial prop: 2')).toBeVisible();

    await page.getByRole('button', { name: 'Count: 2' }).click();
    await expect(page.getByRole('button', { name: 'Count: 3' })).toBeVisible();
  });

  test('adopts the server-rendered DOM instead of replacing it', async ({ page }) => {
    // Hold the client until the server HTML is tagged.
    let release!: () => void;
    const released = new Promise<void>((resolve) => (release = resolve));
    await page.route('**/*.wasm', async (route) => {
      await released;
      await route.continue();
    });

    await page.goto('/examples/hydration', { waitUntil: 'commit' });
    await expect(page.getByRole('heading', { name: 'Hydration', exact: true })).toBeVisible();
    await page.getByRole('button', { name: 'Count: 1' }).evaluate((el) => ((el as any).__ssr = true));
    release();
    await waitForIslands(page);

    await page.getByRole('button', { name: 'Count: 1' }).click();
    const counter = page.getByRole('button', { name: 'Count: 2' });
    await expect(counter).toBeVisible();
    expect(await counter.evaluate((el) => (el as any).__ssr)).toBe(true);
  });
});
