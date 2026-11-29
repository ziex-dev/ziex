import type { Page } from '@playwright/test';

/**
 * Waits until the page's islands are interactive. Call after `goto`/`reload` before
 * clicking or typing: handlers attach when an island hydrates, so earlier events do nothing.
 * The wasm response alone isn't enough; compiling and mounting take longer than the download.
 */
export async function waitForIslands(page: Page): Promise<void> {
  await page.waitForFunction(
    () => {
      const walker = document.createTreeWalker(document.documentElement, NodeFilter.SHOW_COMMENT);
      let hasIsland = false;
      for (let n = walker.nextNode(); n && !hasIsland; n = walker.nextNode()) hasIsland = (n as Comment).data.startsWith('$');
      if (!hasIsland) return true;
      // Islands mount in one pass; the client tags nodes it adopts or creates with `__zx$ref`.
      for (const el of document.querySelectorAll('*')) if ((el as any).__zx$ref !== undefined) return true;
      return false;
    },
    undefined,
    { timeout: 30_000 },
  );
}
