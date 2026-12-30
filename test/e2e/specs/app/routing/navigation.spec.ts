import { test, expect, type Page } from '@playwright/test';
import { waitForIslands } from '../../../helpers/islands';

const heading = (page: Page) => page.getByRole('heading', { level: 1 });
const go = (page: Page, name: 'First' | 'Second') => page.getByRole('link', { name }).click({ noWaitAfter: true });

/** Counts the router's own requests, holding each back by `delay`. */
async function segments(page: Page, delay = 0) {
  const seen: string[] = [];
  await page.route('**/routing/navigation**', async (route) => {
    if (route.request().headers()['prefer']) {
      seen.push(new URL(route.request().url()).pathname);
      await new Promise((done) => setTimeout(done, delay));
    }
    await route.continue().catch(() => {});
  });
  return seen;
}

/** A global a full page load would clear. */
const mark = (page: Page) => page.evaluate(() => void ((window as any).kept = true));
const kept = (page: Page) => page.evaluate(() => (window as any).kept === true);

test.describe('routing/navigation', () => {
  test('segment navigation swaps the page and keeps the layout mounted', async ({ page }) => {
    await page.goto('/routing/navigation');
    await waitForIslands(page);
    await page.getByRole('button', { name: 'Clicks: 0' }).click();
    await expect(page.getByRole('button', { name: 'Clicks: 1' })).toBeVisible();

    await page.getByRole('link', { name: 'Second' }).click();
    await expect(page).toHaveURL(/\/routing\/navigation\/second$/);
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Second page');
    await expect(page.getByRole('button', { name: 'Clicks: 1' })).toBeVisible();

    await page.goBack();
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('First page');
    await expect(page).toHaveURL(/\/routing\/navigation$/);
  });

  test('many clicks and history steps never load a document', async ({ page }) => {
    await page.goto('/routing/navigation');
    await mark(page);
    for (let i = 0; i < 5; i++) {
      await go(page, 'Second');
      await expect(heading(page)).toHaveText('Second page');
      await go(page, 'First');
      await expect(heading(page)).toHaveText('First page');
    }
    await page.goBack();
    await expect(heading(page)).toHaveText('Second page');
    await page.goBack();
    await expect(heading(page)).toHaveText('First page');
    await page.goForward();
    await expect(heading(page)).toHaveText('Second page');
    expect(await kept(page)).toBe(true);
  });

  test('the last of several quick clicks wins', async ({ page }) => {
    await segments(page, 200);
    await page.goto('/routing/navigation');
    await mark(page);
    for (const name of ['Second', 'First', 'Second', 'First', 'Second'] as const) await go(page, name);
    await expect(heading(page)).toHaveText('Second page');
    await expect(page).toHaveURL(/\/routing\/navigation\/second$/);
    expect(await kept(page)).toBe(true);
  });

  test('quick clicks with view transitions keep the page and URL in step', async ({ page }) => {
    await page.goto('/routing/navigation');
    await mark(page);
    await page.evaluate(() => {
      const style = document.createElement('style');
      style.textContent = '@view-transition { navigation: auto }';
      document.body.append(style);
    });
    await page.evaluate(async () => {
      const links = [...document.querySelectorAll<HTMLAnchorElement>('nav a')];
      for (let i = 0; i < 12; i++) {
        links[(i + 1) % 2]!.click();
        await new Promise((done) => setTimeout(done, 10 + i * 5));
      }
      links[1]!.click();
    });
    await expect(page).toHaveURL(/\/routing\/navigation\/second$/);
    await expect(heading(page)).toHaveText('Second page');
    expect(await kept(page)).toBe(true);
  });

  test('replaceState while a page loads does not lose the click', async ({ page }) => {
    await segments(page, 500);
    await page.goto('/routing/navigation');
    await mark(page);
    await go(page, 'Second');
    await page.evaluate(() => history.replaceState(null, '', '?q=1'));
    await expect(heading(page)).toHaveText('Second page');
    expect(await kept(page)).toBe(true);
  });

  test("the app's own pushState loads nothing", async ({ page }) => {
    const seen = await segments(page);
    await page.goto('/routing/navigation');
    await page.evaluate(() => history.pushState(null, '', '?tab=2'));
    await page.waitForTimeout(300);
    expect(seen).toEqual([]);
    await expect(page).toHaveURL(/\?tab=2$/);
  });

  test('a failed request falls back to a full load', async ({ page }) => {
    await page.route('**/routing/navigation/second', (route) =>
      route.request().headers()['prefer'] ? route.abort() : route.continue());
    await page.goto('/routing/navigation');
    await mark(page);
    await go(page, 'Second');
    await expect(heading(page)).toHaveText('Second page');
    await expect.poll(() => kept(page).catch(() => true)).toBe(false);
  });
});
