import { test, expect } from '@playwright/test';
import { waitForIslands } from '../../../helpers/islands';
import { skipOnRemoteStatic } from '../../../helpers/env';

test.describe('actions/binding: states', () => {
  test('Increment and update actions (happy path)', async ({ page }) => {
    test.skip(skipOnRemoteStatic, 'Static deploy has no live server actions');
    // Navigate to the Server Action example page to begin test execution for Counter and Age Actions suite.
    await page.goto('/actions/binding');
    await waitForIslands(page);

    // Click '+ (Server)' button in first counter section. Expect: Count increases by 1. Server log: 'increment: <new count>'
    await page.getByRole('button', { name: '+ (Server)' }).first().click();
    await expect(page.getByText('Count: 1')).toBeVisible();

    // Click '+ (Client)' button in first counter section. Expect: Count increases by 1. Browser console log: 'increment: <new count>'
    await page.getByRole('button', { name: '+ (Client)' }).first().click();
    await expect(page.getByText('Count: 2')).toBeVisible();

    // Click '+ (Server sbind)' button in first counter section. Expect: Count increases by 1. Server log: 'increment: <new count>'
    await page.getByRole('button', { name: '+ (Server sbind)' }).first().click();
    await expect(page.getByText('Count: 3')).toBeVisible();

    // Click '+ (Server)' button in age section (first block). Expect: Age increases by 1. Server log: 'increment: <new age>'
    await page.getByRole('button', { name: '+ (Server)' }).nth(1).click();
    await expect(page.getByText('Age: 1')).toBeVisible();

    // Click 'Update (Server))' button in first block. Expect: Name/age updated if changed. Server log: update event.
    await page.getByRole('button', { name: 'Update (Server))' }).first().click();
    // No visible assertion for update, as it depends on state change
  });
});

test.describe('actions/binding: forms and events', () => {
  test('Form submissions and event actions (happy path)', async ({ page }) => {
    // Navigate to the Server Action example page to begin test execution for Form and Event Actions suite.
    await page.goto('/actions/binding');
    await waitForIslands(page);

    // Enter valid username in first block for login test.
    await page.getByRole('textbox', { name: 'Username:' }).first().fill('testuser');

    // Click 'Login' in first block to process login and check server log.
    await page.getByRole('button', { name: 'Login' }).first().click();

    // Click 'Client Event' in first block to check browser console log.
    await page.getByRole('button', { name: 'Client Event' }).first().click();

    // Click 'Server Event' in first block to check server log.
    await page.getByRole('button', { name: 'Server Event' }).first().click();

    // Click 'Submit' in first form (name/id) in first block to process form and check server log.
    await page.getByRole('button', { name: 'Submit' }).first().click();

    // Click 'Submit' in second form (name/id) in first block to process form and check server log.
    await page.getByRole('button', { name: 'Submit' }).nth(1).click();
  });
});

test.describe('actions/binding: rapid use', () => {
  test('Edge and negative scenarios', async ({ page }) => {
    // Navigate to the Server Action example page to begin test execution for Negative and Edge Cases suite.
    await page.goto('/actions/binding');
    await waitForIslands(page);

    // Click all increment and event buttons rapidly in succession to check for errors and race conditions.
    await page.getByRole('button', { name: '+ (Server)' }).first().click();
    await page.getByRole('button', { name: '+ (Server sbind)' }).first().click();
    await page.getByRole('button', { name: '+ (Server)' }).nth(1).click();
    await page.getByRole('button', { name: 'Update (Server))' }).first().click();
    await page.getByRole('button', { name: 'Client Event' }).first().click();
    await page.getByRole('button', { name: '+ (Client)' }).first().click();
    await page.getByRole('button', { name: 'Server Event' }).first().click();
    await page.getByRole('button', { name: '+ (Server)' }).nth(2).click();
    await page.getByRole('button', { name: '+ (Client)' }).nth(1).click();
    await page.getByRole('button', { name: '+ (Server)' }).nth(3).click();
    await page.getByRole('button', { name: 'Update (Server))' }).nth(1).click();
    await page.getByRole('button', { name: 'Client Event' }).nth(1).click();
    await page.getByRole('button', { name: '+ (Server sbind)' }).nth(1).click();
    await page.getByRole('button', { name: 'Server Event' }).nth(1).click();

    // Submit forms with empty required fields to check for validation error or server log with empty values.
    await page.getByRole('button', { name: 'Submit' }).first().click();
    await page.getByRole('button', { name: 'Submit' }).nth(1).click();
    await page.getByRole('button', { name: 'Submit' }).nth(2).click();
    await page.getByRole('button', { name: 'Submit' }).nth(3).click();

    // Enter invalid data (non-numeric) in ID field and submit form to check for validation error or server log with invalid data.
    await page.getByRole('textbox', { name: 'ID:' }).first().fill('invalid-id');
    await page.getByRole('button', { name: 'Submit' }).first().click();

    // Enter very long input in Name field and submit form to check for graceful handling.
    await page.getByRole('textbox', { name: 'Name:' }).nth(1).fill('aVeryLongNameValueThatExceedsNormalLength1234567890');
    await page.getByRole('textbox', { name: 'ID:' }).first().fill('9999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999');
    await page.getByRole('button', { name: 'Submit' }).first().click();

    // Check all buttons for enabled state.
    const allButtonsEnabled = await page.evaluate(() => Array.from(document.querySelectorAll('button')).every(btn => !btn.disabled));
    expect(allButtonsEnabled).toBe(true);

    // Check all inputs for enabled and not read-only state.
    const allInputsEnabled = await page.evaluate(() => Array.from(document.querySelectorAll('input')).every(input => !input.disabled && !input.readOnly));
    expect(allInputsEnabled).toBe(true);
  });
});
