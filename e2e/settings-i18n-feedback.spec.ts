import { expect, test } from '@playwright/test';
import { assertZeroCspViolations, attachStrictSecurityAudit } from './helpers.js';

test('Settings: i18n en/zh/ja, Dark/Light theme, Android APK updater & Feedback Dialog', async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const audit = await attachStrictSecurityAudit(page);

  await page.goto('/?platform=android&theme=dark&apkUpdate=available');
  await page.getByTestId('nav-tab-settings').click();
  await expect(page.getByTestId('settings-screen')).toBeVisible();

  // Android shows manual APK updater + passive Web OTA status line
  await expect(page.getByTestId('check-apk-update-btn')).toBeVisible();
  await expect(page.getByTestId('web-ota-status-line')).toBeVisible();

  // Open .nomedia Overview
  await page.getByTestId('nomedia-overview-btn').click();
  await expect(page.getByTestId('nomedia-overview-dialog')).toBeVisible();
  await page.keyboard.press('Escape');

  // Open Android Feedback dialog
  await page.getByTestId('feedback-btn').click();
  await expect(page.getByTestId('feedback-dialog')).toBeVisible();
  await page.keyboard.press('Escape');

  // Switch theme to Light
  await page.getByTestId('theme-btn-light').click();
  await expect(page.locator('html')).toHaveAttribute('data-theme', 'light');

  // Switch language to Chinese & Japanese
  await page.getByTestId('lang-chip-zh').click();
  await expect(page.getByTestId('nav-tab-browse')).toContainText('浏览');
  await page.getByTestId('lang-chip-ja').click();
  await expect(page.getByTestId('nav-tab-browse')).toContainText('ブラウズ');

  await assertZeroCspViolations(page);
  audit.assertClean();
});

test('iOS Settings strictly hides manual APK updater and shows passive Web OTA status only', async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const audit = await attachStrictSecurityAudit(page);

  await page.goto('/?platform=ios&theme=light');
  await page.getByTestId('nav-tab-settings').click();
  await expect(page.getByTestId('settings-screen')).toBeVisible();

  await expect(page.getByTestId('web-ota-status-line')).toBeVisible();
  await expect(page.getByTestId('check-apk-update-btn')).toHaveCount(0);
  await expect(page.getByTestId('android-apk-updater-section')).toHaveCount(0);
  await expect(page.getByTestId('nomedia-overview-btn')).toHaveCount(0);

  await assertZeroCspViolations(page);
  audit.assertClean();
});
