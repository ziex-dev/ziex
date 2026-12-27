import { test, expect } from '@playwright/test';
import { isEdgeRuntime } from '../../../helpers/env';

test.describe('caching', () => {
  // Edge instances keep caches of their own, so consecutive requests may not share one.
  test.skip(isEdgeRuntime, 'caches are per instance on edge');

  test('@caching keeps a component until its key is deleted', async ({ page }) => {
    const read = async () => {
      await page.goto('/caching/component');
      return { fresh: await page.locator('#fresh').innerText(), cached: await page.locator('#cached').innerText() };
    };

    const first = await read();
    const second = await read();
    expect(second.cached).toBe(first.cached);
    expect(second.fresh).not.toBe(first.fresh);

    const res = await page.request.post('/caching/component/invalidate');
    expect(await res.json()).toEqual({ deleted: true });
    expect((await read()).cached).not.toBe(first.cached);
  });

  test('a cached page is rendered once and has an ETag', async ({ request }) => {
    const first = await request.get('/caching/page');
    const second = await request.get('/caching/page');
    expect(await second.text()).toBe(await first.text());
    expect(second.headers()['etag']).toBeTruthy();
    expect(second.headers()['cache-control']).toBeTruthy();
  });
});
