// spec: playground test plan
import { test, expect, type FrameLocator, type Locator, type Page } from '@playwright/test';
import { skipOnRemoteStatic } from '../../helpers/env';

// The playground builds an app (server + client wasm) in the browser: runs take a while.
const runTimeout = 180_000;

async function openPlayground(page: Page): Promise<Locator> {
  await page.goto('/playground');
  const run = page.getByRole('button', { name: 'Run' });
  await expect(run).toBeEnabled({ timeout: 60_000 });
  return run;
}

async function pickTemplate(page: Page, name: string) {
  const select = page.getByRole('button', { name: 'Select template' });
  await select.click();
  await page.getByRole('option', { name, exact: true }).click();
  await expect(select).toHaveText(name);
}

const preview = (page: Page): FrameLocator => page.frameLocator('iframe');
const output = (page: Page) => page.getByRole('log', { name: 'Output' });

// The panel starts collapsed (a failed run opens it).
async function openOutput(page: Page) {
  if (!(await output(page).isVisible())) await page.getByRole('button', { name: 'Toggle panel', exact: true }).click();
  await expect(output(page)).toBeVisible();
}

// Clicks until the island in the preview reacts: handlers attach once it hydrates.
async function clickUntil(target: Locator, done: Locator) {
  await expect(async () => {
    await target.click();
    await expect(done).toBeVisible({ timeout: 1_000 });
  }).toPass({ timeout: 30_000 });
}

test.describe('Ziex Playground', () => {
  test.describe.configure({ timeout: 300_000 });

  test('Page Load & Initial State', async ({ page }) => {
    await openPlayground(page);
    if (!skipOnRemoteStatic) {
      await expect(page.getByRole('button', { name: 'Format file' })).toBeVisible();
      await expect(page.getByText('Output', { exact: true })).toBeVisible();
    }
    await expect(page.getByRole('button', { name: /Share/ })).toBeVisible();
    // The default App template.
    await expect(page.getByRole('button', { name: /^app\/pages\/page\.zx/ })).toBeVisible();
    await expect(page.getByRole('button', { name: /^app\/pages\/layout\.zx/ })).toBeVisible();
    await expect(page.getByRole('button', { name: /^app\/routes\/api\/route\.zig/ })).toBeVisible();
  });

  // Builds server and client wasm with the playground's default build.zig.
  test('Default App Run', async ({ page }) => {
    const run = await openPlayground(page);
    await run.click();
    const frame = preview(page);
    await expect(frame.getByRole('heading', { name: 'Home' })).toBeVisible({ timeout: runTimeout });
    await openOutput(page);
    await expect(output(page)).toContainText(/configurer \S+ · client \S+ · server \S+|build reused/);
    await expect(output(page)).toContainText(/GET \/ 200/);
    await expect(output(page)).not.toContainText(/error:/i);

    // `+` updates on the client, `-` through a server event.
    const count = frame.getByRole('button', { name: /^-?\d+$/ });
    await expect(count).toHaveText('0');
    await clickUntil(frame.getByRole('button', { name: '+', exact: true }), frame.getByRole('button', { name: /^[1-9]\d*$/ }));
    const before = Number(await count.textContent());
    await frame.getByRole('button', { name: '-', exact: true }).click();
    await expect(count).toHaveText(String(before - 1), { timeout: 30_000 });
  });

  test('Links in the preview navigate', async ({ page }) => {
    const run = await openPlayground(page);
    await run.click();
    const frame = preview(page);
    await expect(frame.getByRole('heading', { name: 'Home' })).toBeVisible({ timeout: runTimeout });
    await frame.getByRole('link', { name: 'About' }).click();
    await expect(frame.getByRole('heading', { name: 'About' })).toBeVisible({ timeout: 30_000 });
    await expect(page.getByRole('textbox', { name: 'Preview URL' })).toHaveValue('/about');
    await openOutput(page);
    await expect(output(page)).toContainText(/GET \/about 200/);
    await page.getByRole('button', { name: 'Back' }).click();
    await expect(frame.getByRole('heading', { name: 'Home' })).toBeVisible({ timeout: 30_000 });
  });

  test('Shared links keep their own projects', async ({ page, context, browserName }) => {
    test.skip(skipOnRemoteStatic, 'needs the docs page');
    test.skip(browserName === 'webkit', "WebKit doesn't keep the playground's OPFS storage across reloads");
    const links = page.getByRole('link', { name: 'Open in playground' });
    await page.goto('/learn');
    const [first, second] = [await links.nth(0).getAttribute('href'), await links.nth(1).getAttribute('href')];
    const picker = (tab: Page) => tab.getByRole('button', { name: 'Select template' });

    await page.goto(first!);
    await expect(picker(page)).toHaveText(/-[0-9a-f]{4}$/, { timeout: 60_000 });
    const name = (await picker(page).textContent())!;
    const other = await context.newPage();
    await other.goto(second!);
    await expect(picker(other)).toHaveText(/-[0-9a-f]{4}$/, { timeout: 60_000 });
    await expect(picker(other)).not.toHaveText(name);

    await page.reload();
    await expect(picker(page)).toHaveText(name, { timeout: 60_000 });
    await picker(other).click();
    await expect(other.getByRole('option', { name: `Shared: ${name}` })).toBeVisible();
  });

  // Runs the project's own build.zig in the browser.
  test('Build template', async ({ page }) => {
    const run = await openPlayground(page);
    await pickTemplate(page, 'Build');
    await run.click();
    const frame = preview(page);
    await expect(frame.getByRole('heading', { name: 'Build options' })).toBeVisible({ timeout: runTimeout });
    await expect(frame.getByText('Version 0.1.0')).toBeVisible();
    await clickUntil(frame.getByRole('button', { name: /^Count: \d+$/ }), frame.getByRole('button', { name: /^Count: [1-9]\d*$/ }));
  });

  // TODO: enable once ziex-dev/kit builds with Zig 0.18.
  test.skip('Kit template', async ({ page }) => {
    test.skip(skipOnRemoteStatic, 'needs the package proxy');
    const run = await openPlayground(page);
    await pickTemplate(page, 'Kit');
    await run.click();
    const frame = preview(page);
    await expect(frame.getByRole('heading', { name: 'Packages' })).toBeVisible({ timeout: runTimeout });
    await openOutput(page);
    await expect(output(page)).toContainText(/configurer \S+ · .*styles \S+ · .*client \S+ · ziex_app \S+/);
    await clickUntil(frame.getByRole('button', { name: /^Count: \d+$/ }), frame.getByRole('button', { name: /^Count: [1-9]\d*$/ }));
  });

  test('Server action template', async ({ page }) => {
    const run = await openPlayground(page);
    await pickTemplate(page, 'Server action');
    await run.click();
    const frame = preview(page);
    const name = frame.getByPlaceholder('Your name');
    await expect(name).toBeVisible({ timeout: runTimeout });
    await name.fill('Ann');
    await frame.getByRole('button', { name: 'Send' }).click();
    await openOutput(page);
    await expect(output(page)).toContainText('hello, Ann', { timeout: 30_000 });
    await expect(output(page)).toContainText(/POST \/ 200/);
  });

  test('KV template keeps data across requests', async ({ page }) => {
    const run = await openPlayground(page);
    await pickTemplate(page, 'KV');
    await run.click();
    const frame = preview(page);
    await expect(frame.getByText('This page was visited 1 times.')).toBeVisible({ timeout: runTimeout });
    await page.getByRole('button', { name: 'Reload' }).click();
    await expect(frame.getByText('This page was visited 2 times.')).toBeVisible({ timeout: 30_000 });
  });

  test('Database template keeps its rows', async ({ page }) => {
    const run = await openPlayground(page);
    await pickTemplate(page, 'Database');
    await run.click();
    const frame = preview(page);
    const text = frame.getByPlaceholder('Write a note');
    await expect(text).toBeVisible({ timeout: runTimeout });
    await text.fill('Buy milk');
    await frame.getByRole('button', { name: 'Add' }).click();
    await expect(frame.getByText('#1 Buy milk')).toBeVisible({ timeout: 30_000 });
    await page.getByRole('button', { name: 'Reload' }).click();
    await expect(frame.getByText('#1 Buy milk')).toBeVisible({ timeout: 30_000 });
  });

  test('WebSocket template', async ({ page }) => {
    const run = await openPlayground(page);
    await pickTemplate(page, 'WebSocket');
    await run.click();
    const frame = preview(page);
    await expect(frame.getByRole('heading', { name: 'Chat' })).toBeVisible({ timeout: runTimeout });
    await expect(frame.getByText('Welcome!')).toHaveCount(2, { timeout: 30_000 });
    await frame.getByPlaceholder('Write a message').first().fill('Hello');
    await frame.getByRole('button', { name: 'Send' }).first().click();
    // In both lists: the sender's own, and what the other got.
    await expect(frame.getByText('Hello')).toHaveCount(2, { timeout: 30_000 });
  });

  test('Streaming template', async ({ page }) => {
    const run = await openPlayground(page);
    await pickTemplate(page, 'Streaming');
    await run.click();
    const frame = preview(page);
    await expect(frame.getByRole('heading', { name: 'Streaming' })).toBeVisible({ timeout: runTimeout });
    await clickUntil(frame.getByRole('button', { name: 'Start' }), frame.getByText(/From the server: tick \d+/));
    await expect(frame.getByText('From the server: tick 4')).toBeVisible({ timeout: 30_000 });
  });

  test('Queue template runs its job after the response', async ({ page }) => {
    const run = await openPlayground(page);
    await pickTemplate(page, 'Queue');
    await run.click();
    const frame = preview(page);
    const name = frame.getByPlaceholder('Your name');
    await expect(name).toBeVisible({ timeout: runTimeout });
    await name.fill('Ann');
    await frame.getByRole('button', { name: 'Sign up' }).click();
    await openOutput(page);
    await expect(output(page)).toContainText('email to new@example.com: Welcome, Ann', { timeout: 30_000 });
  });

  test('Web Worker template', async ({ page }) => {
    const run = await openPlayground(page);
    await pickTemplate(page, 'Web Worker');
    await run.click();
    const frame = preview(page);
    await expect(frame.getByRole('heading', { name: 'Web Worker' })).toBeVisible({ timeout: runTimeout });
    await clickUntil(frame.getByRole('button', { name: 'Count primes' }), frame.getByText('148933 primes below 2000000'));
  });

  test('Server event template', async ({ page }) => {
    const run = await openPlayground(page);
    await pickTemplate(page, 'Server event');
    await run.click();
    const frame = preview(page);
    const counter = frame.getByRole('button', { name: /Count on the server: 0/ });
    await expect(counter).toBeVisible({ timeout: runTimeout });
    await clickUntil(counter, frame.getByRole('button', { name: /Count on the server: [1-9]/ }));
    await openOutput(page);
    await expect(output(page)).toContainText('count: 1');
  });

  // No layout: the preview adds the client runtime itself. Client logs reach the Output.
  test('Client events template', async ({ page }) => {
    const run = await openPlayground(page);
    await pickTemplate(page, 'Client events');
    await run.click();
    const frame = preview(page);
    const button = frame.getByRole('button', { name: /Clicked 0/ });
    await expect(button).toBeVisible({ timeout: runTimeout });
    await clickUntil(button, frame.getByRole('button', { name: /Clicked [1-9]/ }));
    await openOutput(page);
    await expect(output(page)).toContainText(/\[client\] info: click/);
  });

  test('New project starts from the App template', async ({ page }) => {
    await openPlayground(page);
    await page.getByRole('button', { name: 'Select template' }).click();
    page.once('dialog', (dialog) => void dialog.accept('My App'));
    await page.getByRole('button', { name: 'New project…' }).click();
    await expect(page.getByRole('button', { name: 'Select template' })).toHaveText('my-app');
    await expect(page.getByRole('button', { name: /^app\/pages\/page\.zx/ })).toBeVisible();
  });

  test('Transpiled Zig view', async ({ page }) => {
    await openPlayground(page);
    await page.getByRole('button', { name: 'Playground settings' }).click();
    await page.getByRole('checkbox', { name: /Show transpiled Zig/ }).check();
    const zig = page.getByRole('button', { name: 'Zig', exact: true });
    await expect(zig).toHaveAttribute('aria-pressed', 'true');
    const view = page.getByLabel('Transpiled Zig', { exact: true });
    await expect(view).toContainText('pub fn Page', { timeout: 60_000 });
    await zig.click();
    await expect(view).toHaveCount(0);
  });

  test('Edit Code and Run', async ({ page }) => {
    const run = await openPlayground(page);
    const editor = page.getByRole('textbox').first();
    await editor.click();
    await editor.press('ControlOrMeta+End');
    await editor.type('\n// test comment');
    await run.click();
    await expect(preview(page).getByRole('heading', { name: 'Home' })).toBeVisible({ timeout: runTimeout });
  });

  test('Add New File', async ({ page }) => {
    await openPlayground(page);
    // prompt() blocks the click until it's answered, so the handler goes first.
    page.once('dialog', (dialog) => void dialog.accept('app/pages/test.zx'));
    await page.getByRole('button', { name: /Add new file/ }).click();
    await expect(page.getByRole('button', { name: /^app\/pages\/test\.zx/ })).toBeVisible();
  });

  test('Switch Between Files', async ({ page }) => {
    await openPlayground(page);
    await page.getByRole('button', { name: /^app\/pages\/about\/page\.zx/ }).click();
    await expect(page.getByRole('button', { name: /^app\/pages\/about\/page\.zx/ })).toHaveClass(/pg-tab--active/);
    await page.getByRole('button', { name: /^app\/pages\/page\.zx/ }).click();
    await expect(page.getByRole('button', { name: /^app\/pages\/page\.zx/ })).toHaveClass(/pg-tab--active/);
  });

  test('Close File Tab', async ({ page }) => {
    await openPlayground(page);
    // The × inside the tab closes it; the rest of the tab selects it.
    await page.getByRole('button', { name: /^app\/routes\/api\/route\.zig/ }).getByLabel('Close tab').click();
    await expect(page.getByRole('button', { name: /^app\/routes\/api\/route\.zig/ })).toHaveCount(0);
  });

  test('Share Button', async ({ page }) => {
    await openPlayground(page);
    const share = page.getByRole('button', { name: /Share/ });
    await expect(share).toBeEnabled();
    await share.click();
  });

  test('Format Button', async ({ page }) => {
    test.skip(skipOnRemoteStatic, 'Format status-bar control may not be on static deploy yet');
    await openPlayground(page);
    const format = page.getByRole('button', { name: 'Format file' });
    await expect(format).toBeEnabled();
    await format.click();
    await expect(page.getByText(/Formatted app\/pages\/page\.zx/)).toBeVisible({ timeout: 120_000 });
  });

  test('Output Panel', async ({ page }) => {
    test.skip(skipOnRemoteStatic, 'Output panel controls may not match static deploy UI yet');
    await openPlayground(page);
    await openOutput(page);
    await page.getByRole('button', { name: 'Clear', exact: true }).click();
    await expect(output(page)).toContainText('Build steps, requests and server logs appear here.');
  });

  test('Error Handling', async ({ page }) => {
    const run = await openPlayground(page);
    const editor = page.getByRole('textbox').first();
    await editor.click();
    await editor.press('ControlOrMeta+End');
    await editor.type('\nthis is invalid code');
    await run.click();
    // The typed line itself says "invalid", so look in the output.
    await expect(output(page)).toContainText(/error|failed/i, { timeout: runTimeout });
  });

  test('Keyboard Navigation', async ({ page }) => {
    await page.goto('/playground');
    await page.keyboard.press('Tab');
    await page.keyboard.press('Tab');
    await page.keyboard.press('Tab');
  });

  test('Files persist across reloads', async ({ page, browserName }) => {
    test.skip(browserName === 'webkit', "WebKit doesn't keep the playground's OPFS storage across reloads");
    await openPlayground(page);
    const editor = page.getByRole('textbox').first();
    await editor.click();
    await editor.press('ControlOrMeta+End');
    await editor.type('\n// persist test');
    await page.keyboard.press('ControlOrMeta+s');
    await expect(page.getByRole('status').filter({ hasText: 'Saved' })).toBeVisible({ timeout: 10_000 });
    const run = await openPlayground(page);
    await expect(page.getByRole('textbox').first()).toContainText('// persist test');
    await run.click();
    await expect(preview(page).getByRole('heading', { name: 'Home' })).toBeVisible({ timeout: runTimeout });
  });
});
