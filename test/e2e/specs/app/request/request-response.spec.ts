import { test, expect } from '@playwright/test';

test.describe('request/request-response', () => {
  test('reads the query, headers and cookies', async ({ request }) => {
    const res = await request.get('/request/read?page=2', { headers: { 'X-Test': 'hi', Cookie: 'visitor=ada' } });
    expect(await res.json()).toEqual({ page: 2, header: 'hi', cookie: 'ada' });
  });

  test('sets the status, headers and cookies', async ({ request }) => {
    const res = await request.get('/request/respond');
    expect(res.status()).toBe(201);
    expect(res.headers()['content-type']).toContain('application/json');
    expect(res.headers()['x-custom']).toBe('yes');
    const cookie = res.headers()['set-cookie'];
    expect(cookie).toContain('session=abc');
    expect(cookie).toMatch(/httponly/i);
    expect(cookie).toMatch(/samesite=lax/i);
  });

  test('redirects with the given status', async ({ request }) => {
    const res = await request.get('/request/redirect', { maxRedirects: 0 });
    expect(res.status()).toBe(303);
    expect(res.headers()['location']).toContain('/request/read?page=7');
    expect(await (await request.get('/request/redirect')).json()).toMatchObject({ page: 7 });
  });
});
