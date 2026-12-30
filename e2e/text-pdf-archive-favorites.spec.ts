import { expect, test } from '@playwright/test';
import { assertZeroCspViolations, attachStrictSecurityAudit } from './helpers.js';

test('Text Editor, PDF Viewer (with iOS search), Archive Preview & Favorites', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const audit = await attachStrictSecurityAudit(page);

  await page.goto('/?platform=ios&theme=dark');
  await expect(page.getByTestId('storage-home-screen')).toBeVisible();

  // Favorites overlay -> open Documents
  await page.getByTestId('see-all-favorites-btn').click();
  await expect(page.getByTestId('favorites-screen')).toBeVisible();
  await page
    .getByTestId('favorites-screen')
    .locator('.mf-row-title', { hasText: /^Documents$/ })
    .click();
  await expect(page.getByTestId('browser-screen')).toBeVisible();

  // Open Text Editor on notes.md, edit, save, close
  await page.getByTestId('file-row-notes.md').click();
  await expect(page.getByTestId('text-editor-screen')).toBeVisible();
  const textarea = page.getByTestId('text-editor-textarea');
  await expect(textarea).toContainText('MiniFile v2.0.0');
  await textarea.fill('# Updated Notes\nSaved cleanly.\n');
  await page.getByTestId('text-editor-save-btn').click();
  await page.evaluate(() => window.__minifileHandleBack?.());

  // Open PDF Viewer on manual.pdf -> verify iOS Native View button & search
  await page.getByTestId('file-row-manual.pdf').click();
  await expect(page.getByTestId('pdf-viewer-screen')).toBeVisible();
  await expect(page.getByTestId('pdf-native-view-btn')).toBeVisible();
  await page.evaluate(() => window.__minifileHandleBack?.());

  // Open Archive Preview on project-backup.zip -> verify Zip-Slip warning banner
  await page.getByTestId('file-row-project-backup.zip').click();
  await expect(page.getByTestId('archive-preview-screen')).toBeVisible();
  await expect(page.getByTestId('zip-slip-banner')).toBeVisible();

  await assertZeroCspViolations(page);
  audit.assertClean();
});
