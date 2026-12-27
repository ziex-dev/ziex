import { test, expect } from '@playwright/test';

// Sections take ~700ms (profile), ~1600ms (posts) and ~500ms (stats). Native renders
// them in parallel, edge one after another in page order: profile fills before posts on both.
test.describe('rendering/streaming', () => {
  test('sections stream in as they resolve, not in one shot', async ({ page }) => {
    // A static deploy prerenders the final HTML, so there is nothing to stream.
    test.skip(!!process.env.BASE_URL, 'static deploys are prerendered');

    // Start checking as soon as the response begins, before the stream finishes.
    await page.goto('/rendering/streaming', { waitUntil: 'commit' });

    // Placeholders arrive with the first chunk.
    await expect(page.getByRole('heading', { name: 'Recent Posts (.....)' })).toBeVisible();

    // Profile fills in while posts are still pending: a one-shot response would deliver both together.
    await expect(page.getByText('Name: Ziguana')).toBeVisible();
    await expect(page.getByRole('heading', { name: 'Recent Posts (.....)' })).toBeVisible();

    // Then the rest replace their placeholders.
    await expect(page.getByRole('heading', { name: 'Recent Posts (3)' })).toBeVisible();
    await expect(page.getByText('Total Users: 12,847')).toBeVisible();
    await expect(page.getByRole('heading', { name: 'Recent Posts (.....)' })).toHaveCount(0);
  });

  test('every section shows its final content', async ({ page }) => {
    await page.goto('/rendering/streaming');
    await expect(page.getByText('Name: Ziguana')).toBeVisible();
    await expect(page.getByRole('heading', { name: 'Recent Posts (3)' })).toBeVisible();
    await expect(page.getByText('Total Users: 12,847')).toBeVisible();
  });
});
