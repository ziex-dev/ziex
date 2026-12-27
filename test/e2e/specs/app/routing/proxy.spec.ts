import { test, expect } from '@playwright/test';

test.describe('routing/proxy', () => {
  test('a proxy changes the response after the handler ran', async ({ request }) => {
    const res = await request.get('/routing/proxy');
    expect(await res.text()).toBe('handled');
    expect(res.headers()['x-served-by']).toBe('ziex');
  });

  test('abort skips the handler, and outer proxies still finish', async ({ request }) => {
    const res = await request.get('/routing/proxy/private');
    expect(res.status()).toBe(401);
    expect(await res.text()).not.toContain('secret');
    expect(res.headers()['x-served-by']).toBe('ziex');
  });

  test('a proxy that does not abort lets the request through', async ({ request }) => {
    const res = await request.get('/routing/proxy/private', { headers: { Authorization: 'Bearer token' } });
    expect(res.status()).toBe(200);
    expect(await res.text()).toBe('secret');
  });
});
