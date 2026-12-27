import { test, expect, type Page } from '@playwright/test';
import { waitForIslands } from '../../helpers/islands';
import { withExternalDb } from '../../helpers/env';

const studios = [
  { name: 'SQLite (client)', path: '/examples/sqlite/client', missing: 'no such column: age' },
  { name: 'SQLite (server)', path: '/examples/sqlite/server', missing: 'no such column: age' },
  { name: 'Postgres', path: '/examples/postgres', missing: 'column "age" does not exist', external: true },
  { name: 'MySQL', path: '/examples/mysql', missing: "Unknown column 'age' in 'field list'", external: true },
];

for (const studio of studios) {
  test.describe(`${studio.name} Studio`, () => {
    test.skip(!!studio.external && !withExternalDb, 'needs E2E_EXTERNAL_DB=1 and a database URL');

    const open = async (page: Page) => {
      await page.goto(studio.path);
      await waitForIslands(page);
      await expect(page.locator('.studio-table', { hasText: 'customers' })).toBeVisible();
      return page.getByRole('textbox', { name: 'SQL' });
    };

    const write = async (page: Page, sql: string) => {
      await page.getByRole('textbox', { name: 'SQL' }).click();
      await page.keyboard.press('ControlOrMeta+a');
      await page.keyboard.type(sql);
    };

    test('opens and filters tables', async ({ page }) => {
      const editor = await open(page);
      await page.locator('.studio-table', { hasText: 'customers' }).click();
      await expect(editor).toHaveText('SELECT * FROM customers LIMIT 100;');
      await expect(page.locator('.studio-grid th')).toHaveText(['id', 'name', 'email']);
      await expect(page.locator('.studio-grid td', { hasText: /^Ada$/ })).toBeVisible();
      await expect(page.locator('.studio-diagnostic')).toBeHidden();

      await page.locator('.studio-search').fill('zzz');
      await expect(page.locator('.studio-table', { hasText: 'customers' })).toBeHidden();
    });

    test('highlights, completes and describes names', async ({ page }) => {
      const editor = await open(page);
      await editor.click();
      await page.keyboard.type('SELECT id, na');
      await expect(page.getByRole('option', { selected: true })).toContainText('name');
      await page.keyboard.press('Enter');
      await page.keyboard.type(' FROM customers');
      await expect(editor).toHaveText('SELECT id, name FROM customers');
      await expect(editor.locator('.tok-keyword').first()).toHaveText('SELECT');

      await page.keyboard.press('Escape');
      // Exact, for the word itself: until it's highlighted, only the whole line has that text.
      await editor.getByText('customers', { exact: true }).hover();
      const tip = page.getByRole('tooltip');
      await expect(tip).toContainText('table customers');
      await expect(tip).toContainText('email');
    });

    test('reports DB errors in place and runs each statement', async ({ page }) => {
      const editor = await open(page);
      await write(page, 'SELECT id FROM customers;\nSELECT age FROM customers;');
      await expect(page.locator('.studio-diagnostic')).toContainText(studio.missing);
      await expect(editor.locator('.zxe-error')).toHaveText(['age']);

      await editor.press('ControlOrMeta+Enter');
      await expect(page.locator('.studio-result-tabs button')).toHaveText(['Result 1', 'Result 2']);
      await expect(page.locator('.studio-result-tabs .failed')).toHaveText('Result 2');
      await expect(page.locator('.studio-result-error')).toContainText(studio.missing);
      await expect(page.locator('.studio-result-error')).toContainText('Ln 2, Col 8');
      await expect(page.locator('.studio-run')).toBeEnabled();

      await page.locator('.studio-result-tabs button', { hasText: 'Result 1' }).click();
      await expect(page.locator('.studio-grid th')).toHaveText(['id']);
    });

    test('edits rows and warns before dropping a table', async ({ page }) => {
      await open(page);
      // Its own table: the server's database is shared with the other tests.
      const table = `pets_${Date.now()}_${test.info().workerIndex}`;
      await write(page, `CREATE TABLE ${table} (id INTEGER PRIMARY KEY, name VARCHAR(20));\nINSERT INTO ${table} VALUES (1, 'Rex'), (2, 'Tom');`);
      await page.locator('.studio-run').click();
      const row = page.locator('.studio-table', { hasText: table });
      await row.click();

      const cell = page.locator('.studio-grid td', { hasText: /^Rex$/ });
      await cell.dblclick();
      const input = page.getByRole('textbox', { name: 'Value' });
      await expect(input).toHaveValue('Rex');
      await input.fill('Max');
      await input.press('Enter');
      await expect(page.getByText('1 unsaved change(s)')).toBeVisible();
      await page.getByRole('button', { name: 'Apply' }).click();
      await expect(page.getByText('Saved 1 row(s)')).toBeVisible();
      await expect(page.locator('.studio-grid td', { hasText: /^Max$/ })).toBeVisible();

      const filter = page.getByRole('textbox', { name: 'Filter name' });
      await filter.fill('tom');
      await filter.press('Enter');
      await expect(page.locator('.studio-grid td', { hasText: /^Max$/ })).toBeHidden();
      await expect(page.locator('.studio-grid td', { hasText: /^Tom$/ })).toBeVisible();

      await write(page, `DROP TABLE ${table};`);
      await page.locator('.studio-run').click();
      await expect(page.getByRole('alert')).toContainText("can't be undone");
      await page.getByRole('button', { name: 'Run anyway' }).click();
      await expect(row).toBeHidden();
    });

    test('keeps query tabs across reloads', async ({ page }) => {
      const editor = await open(page);
      await write(page, 'SELECT 1;');
      await page.getByRole('button', { name: 'New query' }).click();
      await write(page, 'SELECT 2 AS two;');
      const tabs = page.locator('.studio-tab > button:first-child');
      await expect(tabs).toHaveText(['Query 1', 'Query 2']);
      // Highlighted in a later task than the one that stores the tabs.
      await expect(editor.locator('.tok-keyword')).toHaveText(['SELECT', 'AS']);

      await page.reload();
      await waitForIslands(page);
      await expect(tabs).toHaveText(['Query 1', 'Query 2']);
      await expect(editor).toHaveText('SELECT 2 AS two;');
      await page.locator('.studio-tab > button', { hasText: 'Query 1' }).click();
      await expect(editor).toHaveText('SELECT 1;');
    });
  });
}
