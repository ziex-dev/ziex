import { test, expect, type Page } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';

function collectErrors(page: Page) {
  const errors: string[] = [];
  page.on('pageerror', (e) => errors.push(e.message));
  page.on('console', (m) => {
    if (m.type() === 'error') errors.push(m.text());
  });
  return errors;
}

async function canvasHash(page: Page, feature: string) {
  return page.evaluate((id) => {
    const c = document.querySelector(`canvas.feature-canvas[data-feature="${id}"]`) as HTMLCanvasElement;
    const data = c.getContext('2d')!.getImageData(0, 0, c.width, c.height).data;
    let h = 0, lit = 0;
    for (let i = 0; i < data.length; i += 4) {
      h = (h * 31 + data[i]! + data[i + 1]! * 7 + data[i + 2]! * 13) | 0;
      if (data[i + 3]! > 0) lit++;
    }
    return { h, lit };
  }, feature);
}

test.describe('landing page', () => {
  test('control flow tabs cover if, for and while', async ({ page }) => {
    await page.goto('/');
    const tabs = page.locator('#control-flow-tabs');
    const cases: [string, string][] = [
      ['If', 'if (props.is_admin)'],
      ['For', 'for (props.items)'],
      ['While', 'while ('],
    ];
    for (const [name, code] of cases) {
      // The radios are hidden; visitors click their labels.
      await tabs.locator('.code-example-tabs').getByText(name, { exact: true }).click();
      await expect(tabs.getByRole('radio', { name, exact: true })).toBeChecked();
      await expect(tabs.locator('.code-example-panel:visible')).toContainText(code);
    }
  });

  test.skip('feature canvases draw and animate', async ({ page }) => {
    await page.goto('/');
    await waitForIslands(page);
    const ids = await page.$$eval('canvas.feature-canvas', (els) => els.map((e) => e.getAttribute('data-feature')!));
    expect(ids.length).toBeGreaterThanOrEqual(8);
    for (const id of ids) {
      const canvas = page.locator(`canvas.feature-canvas[data-feature="${id}"]`);
      await canvas.scrollIntoViewIfNeeded();
      await expect.poll(async () => (await canvasHash(page, id)).lit).toBeGreaterThan(1000);
      const first = await canvasHash(page, id);
      await expect.poll(async () => (await canvasHash(page, id)).h, { timeout: 5000 }).not.toBe(first.h);
    }
  });

  // Home code blocks sit in sections that opt out of copy buttons; the install box has one.
  test.skip('install box copy button copies the command', async ({ page, context, browserName }) => {
    test.skip(browserName !== 'chromium', 'clipboard permissions are chromium-only');
    await context.grantPermissions(['clipboard-read', 'clipboard-write']);
    await page.goto('/');
    await waitForIslands(page);
    const button = page.locator('.install-box .copy-button').first();
    await expect(button).toBeAttached();
    // Reference: the command text without prompts and notes.
    const code = await button.evaluate((b) => {
      const box = b.closest('.install-box')!;
      let install: Element | null = null;
      const checked = box.querySelector<HTMLInputElement>('.install-tab-radio:checked');
      if (checked) install = box.querySelector('#content-' + checked.id.replace('tab-', ''))?.querySelector('.install-code') ?? null;
      install ??= box.querySelector('.install-code');
      install = install!.cloneNode(true) as Element;
      install.querySelectorAll('.install-prompt, .hl-comment').forEach((e) => e.remove());
      const lines = install.querySelectorAll('.install-code-multiline > div');
      return lines.length > 0 ? Array.from(lines).map((l) => l.textContent!.trim()).join(' && ') : install.textContent!.trim();
    });
    expect(code.length).toBeGreaterThan(0);
    await button.click({ force: true });
    await expect(button).toHaveClass(/copied/);
    expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(code);
    await expect(button).not.toHaveClass(/copied/, { timeout: 4000 });
  });

  test.skip('runners dash across sections and react to clicks', async ({ page }) => {
    await page.goto('/');
    await waitForIslands(page);
    await expect(page.locator('.section-runner').first()).toBeAttached();
    // Section runners come first in the DOM; the footer runner gets the first persona.
    const wrap = page.locator('footer .footer-runner-wrap');
    await wrap.scrollIntoViewIfNeeded();
    const transform = () => wrap.evaluate((el) => (el as HTMLElement).style.transform);
    const before = await transform();
    await expect.poll(transform).not.toBe(before);

    const bubble = wrap.locator('.footer-runner-bubble');
    await expect(bubble).toHaveText('catch me!');
    await wrap.locator('.footer-runner-mascot').click({ force: true });
    await expect(bubble).toHaveText('oops!');
    await expect(wrap).toHaveClass(/is-paused/);
  });

  test('Ziggy patrols the Control Flow box', async ({ page }) => {
    await page.goto('/');
    await waitForIslands(page);
    const target = page.locator('.feature-example', { has: page.locator('#control-flow-tabs') });
    await target.scrollIntoViewIfNeeded();
    // One Ziggy: a back and a front layer.
    const layers = page.locator('.ziggy-crawler');
    await expect.poll(() => layers.count()).toBe(2);
    const back = target.locator('xpath=..').locator('.ziggy-crawler--back');
    const transform = () => back.evaluate((el) => (el as HTMLElement).style.transform);
    await expect.poll(transform).toContain('translate(');
    const before = await transform();
    await expect.poll(transform, { timeout: 6000 }).not.toBe(before);
    await expect(back.locator('svg')).toHaveAttribute('class', /ziggy/);
  });
});