import { test, expect } from '@playwright/test';

test.describe('api/websocket', () => {
  test('greets on open and echoes messages', async ({ page }) => {
    await page.goto('/');
    const received = await page.evaluate(
      () =>
        new Promise<string[]>((resolve, reject) => {
          const messages: string[] = [];
          const socket = new WebSocket(`ws://${location.host}/api/websocket`);
          socket.onerror = () => reject(new Error('websocket failed'));
          socket.onmessage = async (e) => {
            messages.push(typeof e.data === 'string' ? e.data : await new Response(e.data).text());
            if (messages.length === 1) socket.send('hi');
            if (messages.length === 2) {
              socket.close();
              resolve(messages);
            }
          };
        }),
    );
    expect(received).toEqual(['Welcome to the WebSocket!', 'You said: hi']);
  });
});
