import { test, expect } from '@playwright/test';

test.describe('rendering/expressions', () => {
  test.beforeEach(async ({ page }) => {
    await page.goto('/rendering/expressions');
  });

  test('formats each type as text', async ({ page }) => {
    const expected = { string: 'Alice', integer: '42', float: '$19.99', boolean: 'true', enum: 'approved', null: '' };
    for (const [id, text] of Object.entries(expected)) await expect(page.locator(`#${id}`)).toHaveText(text);
  });

  test('escapes HTML unless @escaping is none', async ({ page }) => {
    await expect(page.locator('#escaped')).toHaveText('<strong>Bold</strong>');
    await expect(page.locator('#escaped strong')).toHaveCount(0);
    await expect(page.locator('#raw strong')).toHaveText('Bold');
  });

  test('spread, shorthand and template attributes', async ({ page }) => {
    const spread = page.getByRole('button', { name: 'Spread' });
    await expect(spread).toHaveAttribute('class', 'btn');
    await expect(spread).toHaveAttribute('title', 'Spread');
    await expect(page.getByRole('button', { name: 'Shorthand' })).toHaveAttribute('class', 'primary');
    await expect(page.getByRole('link', { name: 'Template' })).toHaveAttribute('href', '/users/Alice/42');
  });
});
