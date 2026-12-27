import { test, expect, type Page } from '@playwright/test';
import { waitForIslands } from '../../../helpers/islands';

// Typed browser bindings (`zx.client.web`) driven from Zig.
test.describe('client/web-apis', () => {
  test.beforeEach(async ({ page }) => {
    await page.goto('/client/web-apis');
    await waitForIslands(page);
    await expect(page.getByRole('heading', { level: 1, name: 'Web APIs' })).toBeVisible();
  });

  async function pixel(page: Page, x: number, y: number) {
    return page.evaluate(([px, py]) => {
      const canvas = document.getElementById('web-canvas') as HTMLCanvasElement;
      return Array.from(canvas.getContext('2d')!.getImageData(px!, py!, 1, 1).data);
    }, [x, y]);
  }

  test('draws on a canvas', async ({ page }) => {
    expect(await pixel(page, 50, 50)).toEqual([0, 0, 0, 0]);
    await page.locator('#web-draw').click();
    await expect.poll(() => pixel(page, 50, 50)).toEqual([255, 0, 0, 255]);
    expect(await pixel(page, 150, 50)).toEqual([0, 0, 255, 255]);
  });

  test('drag and drop reorders the list', async ({ page }) => {
    await page.locator('#web-item-2').dragTo(page.locator('#web-item-1'));
    await expect(page.locator('#web-dropped')).toHaveText('Moved web-item-2 before web-item-1');
    await expect(page.locator('.web-sort-item')).toHaveCount(4);
    await expect(page.locator('.web-sort-item').nth(0)).toHaveAttribute('id', 'web-item-2');
    await expect(page.locator('.web-sort-item').nth(1)).toHaveAttribute('id', 'web-item-1');
  });

  test('requestAnimationFrame calls back into Zig', async ({ page }) => {
    await page.locator('#web-frames').click();
    await expect(page.locator('#web-frame-count')).toHaveText('10 frames');
  });

  test('non-bubbling mouseenter reaches its handler', async ({ page }) => {
    await page.locator('#web-hover').hover();
    await expect(page.locator('#web-hovered')).toHaveText('Entered');
  });

  test('ships only the bindings the app imports', async ({ page }) => {
    // The build puts them on the first line of the client script.
    const src = await page.locator('script[src*="/assets/_/app."]').getAttribute('src');
    const script = await (await page.request.get(new URL(src!, page.url()).href)).text();
    const glue = script.match(/^\{const __zx_web=(\(.*);\n/)?.[1]?.length ?? 0;
    expect(glue).toBeGreaterThan(0);
    // The full table is ~190 KB; one app should need a small slice of it.
    expect(glue).toBeLessThan(40_000);
  });
});
