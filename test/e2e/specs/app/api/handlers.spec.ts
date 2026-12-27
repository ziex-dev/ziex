import { test, expect } from '@playwright/test';
import { skipOnRemoteStatic } from '../../../helpers/env';

test.describe('api/handlers', () => {
  test('GET /api-route returns method and path json', async ({ request }) => {
    const res = await request.get('/api/handlers');
    expect(res.ok()).toBeTruthy();
    await expect(res).toBeOK();
    const body = await res.json();
    expect(body).toEqual({
      method: 'GET',
      path: '/api/handlers',
    });
  });

  test('POST /api-route creates a user from json body', async ({ request }) => {
    test.skip(skipOnRemoteStatic, 'Static deploy has no live POST API handlers');
    const res = await request.post('/api/handlers', {
      data: { name: 'E2E Alice' },
    });
    expect(res.ok()).toBeTruthy();
    const body = await res.json();
    expect(body).toMatchObject({
      id: 1,
      name: 'E2E Alice',
      status: 'created',
    });
  });

  test('POST /api-route without name returns validation message', async ({ request }) => {
    test.skip(skipOnRemoteStatic, 'Static deploy has no live POST API handlers');
    const res = await request.post('/api/handlers', {
      data: {},
    });
    expect(res.ok()).toBeTruthy();
    const body = await res.json();
    expect(body).toMatchObject({
      message: '`name` field is required',
    });
  });

  test('each method has its handler, and Route takes the rest', async ({ request }) => {
    expect(await (await request.get('/api/methods')).text()).toBe('get');
    expect(await (await request.put('/api/methods', { data: 'body' })).text()).toBe('body');
    const other = await request.delete('/api/methods');
    expect(other.status()).toBe(405);
    expect(await other.text()).toBe('other');
  });
});
