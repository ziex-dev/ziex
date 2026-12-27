import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';

test.describe('JSX example', () => {
  test('each library mounts with props from Zig and keeps its own state', async ({ page }) => {
    await page.goto('/examples/jsx');
    await waitForIslands(page);
    await expect(page.getByRole('heading', { level: 1, name: 'JSX' })).toBeVisible();

    for (const [library, initial] of [['React', 1], ['Preact', 2], ['Vue', 3]] as const) {
      const counter = page.getByRole('region', { name: library, exact: true });
      // Rendered by the library alone, so once it shows it is interactive.
      await expect(counter.getByText(`Count: ${initial}`)).toBeVisible();
      await counter.getByRole('button', { name: 'Increment' }).click();
      await expect(counter.getByText(`Count: ${initial + 1}`)).toBeVisible();
      await counter.getByRole('button', { name: 'Decrement' }).click();
      await expect(counter.getByText(`Count: ${initial}`)).toBeVisible();
    }
  });

  test('a React component follows the state of the Ziex one around it', async ({ page }) => {
    await page.goto('/examples/jsx');
    await waitForIslands(page);

    const shared = page.getByRole('region', { name: 'React in Ziex' });
    await expect(shared.getByText('Doubled in React: 2')).toBeVisible();
    await shared.getByRole('button', { name: 'Increment' }).click();
    await expect(shared.getByText('Count: 2')).toBeVisible();
    await expect(shared.getByText('Doubled in React: 4')).toBeVisible();
  });
});
