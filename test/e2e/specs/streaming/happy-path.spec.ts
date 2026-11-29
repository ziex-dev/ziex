import { test, expect } from '@playwright/test';

// Sections resolve at ~500ms (stats), ~700ms (profile) and ~1600ms (posts).
test.describe('Streaming Example', () => {
  test('sections stream in as they resolve, not in one shot', async ({ page }) => {
    // A static deploy prerenders the final HTML, so there is nothing to stream.
    test.skip(!!process.env.BASE_URL, 'static deploys are prerendered');

    // Start checking as soon as the response begins, before the stream finishes.
    await page.goto('/examples/streaming', { waitUntil: 'commit' });

    // Placeholders arrive with the first chunk.
    await expect(page.getByRole('heading', { name: 'Recent Posts (.....)' })).toBeVisible();

    // Faster sections fill in while the slowest is still pending.
    await expect(page.getByText('Total Users: 12,847')).toBeVisible();
    await expect(page.getByText('Name: Ziguana')).toBeVisible();
    await expect(page.getByRole('heading', { name: 'Recent Posts (.....)' })).toBeVisible();

    // The slowest section replaces its placeholder last.
    await expect(page.getByRole('heading', { name: 'Recent Posts (3)' })).toBeVisible();
    await expect(page.getByRole('heading', { name: 'Recent Posts (.....)' })).toHaveCount(0);
  });

  test('every section shows its final content', async ({ page }) => {
    await page.goto('/examples/streaming');
    await expect(page.getByText('Name: Ziguana')).toBeVisible();
    await expect(page.getByRole('heading', { name: 'Recent Posts (3)' })).toBeVisible();
    await expect(page.getByText('Total Users: 12,847')).toBeVisible();
  });
});
