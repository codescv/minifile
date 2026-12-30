import { expect, test } from '@playwright/test';
import { assertZeroCspViolations, attachStrictSecurityAudit } from './helpers.js';

test('Transfer Tab, HTTP & FTP Server, Hotspot Direct pull-only password & Consent Dialog', async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const audit = await attachStrictSecurityAudit(page);

  await page.goto('/?platform=android&theme=dark&consent=1');
  await expect(page.getByTestId('peer-consent-dialog')).toBeVisible();
  await page.getByRole('button', { name: 'Accept' }).click();
  await expect(page.getByTestId('peer-consent-dialog')).toHaveCount(0);

  // Switch to Transfer tab
  await page.getByTestId('nav-tab-transfer').click();
  await expect(page.getByTestId('transfer-screen')).toBeVisible();

  // Enable unified HTTP & FTP server
  await page.getByRole('switch', { name: 'HTTP & FTP Server' }).click();
  await expect(page.getByTestId('server-running-details')).toBeVisible();

  // Open Hotspot Direct sheet, start hotspot, verify QR + pull-only password reveal & clear on close
  await page.getByTestId('hotspot-direct-btn').click();
  await expect(page.getByTestId('hotspot-direct-sheet')).toBeVisible();
  await page.getByRole('button', { name: 'Start Hotspot' }).click();
  await expect(page.getByTestId('hotspot-password-value')).toHaveText('••••••••');
  await page.getByRole('button', { name: 'Show password' }).click();
  await expect(page.getByTestId('hotspot-password-value')).not.toHaveText('••••••••');
  await page.keyboard.press('Escape');
  await expect(page.getByTestId('hotspot-direct-sheet')).toHaveCount(0);

  // Reopen -> password MUST be masked again (cleared on close)
  await page.getByTestId('hotspot-direct-btn').click();
  await expect(page.getByTestId('hotspot-password-value')).toHaveText('••••••••');

  await assertZeroCspViolations(page);
  audit.assertClean();
});

test('iOS Transfer shows HTTP PIN auth row & Add Server FTP Test Connection', async ({ page }) => {
  await page.setViewportSize({ width: 844, height: 390 });
  const audit = await attachStrictSecurityAudit(page);

  await page.goto('/?platform=ios&theme=light');
  await page.getByTestId('add-server-btn').click();
  await expect(page.getByTestId('server-dialog')).toBeVisible();
  await page.getByPlaceholder('192.168.1.20').fill('192.168.1.55');
  await page.getByRole('button', { name: 'Test Connection' }).click();
  await expect(page.locator('[data-testid="server-dialog"]')).toContainText('220 MiniFile FTP');
  await page.keyboard.press('Escape');

  await page.getByTestId('nav-tab-transfer').click();
  await expect(page.getByTestId('http-pin-row')).toBeVisible();

  await assertZeroCspViolations(page);
  audit.assertClean();
});
