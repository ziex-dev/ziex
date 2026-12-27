import { test, expect, type Page } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';

// One pass over each listed example without a spec of its own here.
// Framework behaviour is covered in depth by specs/app.
const click = (page: Page, name: string) => page.getByRole('button', { name, exact: true }).click();

const examples: { path: string; heading: string; use?: (page: Page) => Promise<void> }[] = [
  {
    path: 'counter',
    heading: 'Counter',
    use: async (page) => {
      await click(page, 'Increment');
      await expect(page.getByRole('heading', { name: 'Count: 1' })).toBeVisible();
    },
  },
  {
    path: 'todo',
    heading: 'Todo List',
    use: async (page) => {
      await page.getByRole('textbox', { name: 'Todo', exact: true }).fill('Smoke todo');
      await click(page, 'Add');
      await expect(page.getByText('Smoke todo')).toBeVisible();
    },
  },
  {
    path: 'event',
    heading: 'Events',
    use: async (page) => {
      await click(page, 'Click me');
      await expect(page.locator('pre')).toContainText('click');
    },
  },
  {
    path: 'hydration',
    heading: 'Hydration',
    use: async (page) => {
      await page.getByRole('button', { name: 'Count: 1' }).click();
      await expect(page.getByRole('button', { name: 'Count: 2' })).toBeVisible();
    },
  },
  {
    path: 'streaming',
    heading: 'Streaming',
    use: (page) => expect(page.getByRole('heading', { name: 'Recent Posts (3)' })).toBeVisible(),
  },
  {
    path: 'routing',
    heading: 'Routing',
    use: async (page) => {
      await page.getByRole('navigation', { name: 'Products' }).getByRole('link', { name: 'Keyboard' }).click();
      await expect(page.getByRole('heading', { level: 2, name: 'Keyboard' })).toBeVisible();
    },
  },
  { path: 'form', heading: 'Forms' },
  { path: 'form/file', heading: 'File Upload' },
  { path: 'auth', heading: 'Auth' },
  {
    path: 'client-action',
    heading: 'Client Actions',
    use: async (page) => {
      await click(page, 'Send');
      await expect(page.getByText(/Sent:\s*1/)).toBeVisible();
    },
  },
  {
    path: 'server-form',
    heading: 'Server Actions',
    use: async (page) => {
      await click(page, 'Increment on server');
      await expect(page.getByText(/Count:\s*1/)).toBeVisible({ timeout: 10_000 });
    },
  },
  {
    path: 'server-form-validation',
    heading: 'Validation',
    use: async (page) => {
      await page.getByRole('textbox', { name: /Seat/ }).fill('7');
      await click(page, 'Reserve');
      await expect(page.getByRole('status')).toHaveText('Seat 7 reserved for Ziex.', { timeout: 10_000 });
    },
  },
  {
    path: 'kv',
    heading: 'KV',
    use: (page) => expect(page.getByText(/Visit count:\s*\d+/)).toBeVisible(),
  },
  {
    path: 'async',
    heading: 'Timers & Fetch',
    use: async (page) => {
      await click(page, 'Fetch API');
      await expect(page.getByText('Status: Fetch complete')).toBeVisible();
    },
  },
  {
    path: 'worker',
    heading: 'Web Workers',
    use: async (page) => {
      await click(page, 'Add note');
      await expect(page.getByText(/Notes stored:\s*[1-9]/)).toBeVisible();
    },
  },
  {
    path: 'web',
    heading: 'Web APIs',
    use: async (page) => {
      await click(page, 'Count 10 frames');
      await expect(page.getByText('10 frames', { exact: true })).toBeVisible();
    },
  },
];

test.describe('Listed examples', () => {
  for (const { path, heading, use } of examples) {
    test(path, async ({ page }) => {
      await page.goto(`/examples/${path}`);
      await expect(page.getByRole('heading', { level: 1, name: heading, exact: true })).toBeVisible();
      await waitForIslands(page);
      await use?.(page);
    });
  }
});
