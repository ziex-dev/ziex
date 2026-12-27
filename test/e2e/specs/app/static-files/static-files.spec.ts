import { test, expect } from '@playwright/test';

test.describe('static-files', () => {
  test('public/ is served from the root and assets/ under /assets', async ({ request }) => {
    const text = await request.get('/hello.txt');
    expect(text.status()).toBe(200);
    expect(await text.text()).toBe('hello from public\n');

    const css = await request.get('/assets/hello.css');
    expect(css.status()).toBe(200);
    expect(css.headers()['content-type']).toContain('text/css');
  });
});
