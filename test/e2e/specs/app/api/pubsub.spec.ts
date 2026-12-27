import { test, expect } from '@playwright/test';
import { isEdgeRuntime } from '../../../helpers/env';

test.describe('api/pubsub', () => {
  test('publish reaches the other subscribers but not the sender', async ({ page }) => {
    test.skip(isEdgeRuntime, 'needs a Durable Object; test/edge/sockets.test.ts covers it');
    await page.goto('/');
    const received = await page.evaluate(async () => {
      const open = async () => {
        const socket = new WebSocket(`ws://${location.host}/api/pubsub`);
        const messages: string[] = [];
        await new Promise<void>((resolve, reject) => {
          socket.onerror = () => reject(new Error('websocket failed'));
          socket.onmessage = async (e) => {
            messages.push(typeof e.data === 'string' ? e.data : await new Response(e.data).text());
            resolve();
          };
        });
        return { socket, messages };
      };
      const [a, b] = [await open(), await open()];
      a.socket.send('from a');
      while (b.messages.length < 2) await new Promise((r) => setTimeout(r, 20));
      b.socket.send('from b');
      while (a.messages.length < 2) await new Promise((r) => setTimeout(r, 20));
      a.socket.close();
      b.socket.close();
      return { a: a.messages, b: b.messages };
    });
    expect(received).toEqual({ a: ['ready', 'from b'], b: ['ready', 'from a'] });
  });
});
