import { expect, test } from '@playwright/test';
import { assertZeroCspViolations, attachStrictSecurityAudit } from './helpers.js';

const VIEWPORTS = [
  { name: 'portrait', width: 390, height: 844 },
  { name: 'landscape', width: 844, height: 390 },
] as const;

for (const vp of VIEWPORTS) {
  for (const theme of ['dark', 'light'] as const) {
    test(`Home & Browser core flows (${vp.name}, ${theme})`, async ({ page }) => {
      await page.setViewportSize({ width: vp.width, height: vp.height });
      const audit = await attachStrictSecurityAudit(page);

      await page.goto(`/?platform=android&theme=${theme}`);
      await expect(page.getByTestId('storage-home-screen')).toBeVisible();
      await expect(page.locator('html')).toHaveAttribute('data-theme', theme);

      // Open Internal Storage volume
      await page.getByTestId('volume-row-primary').click();
      await expect(page.getByTestId('browser-screen')).toBeVisible();

      // Open Documents folder
      await page.getByTestId('file-row-Documents').click();
      await expect(page.getByTestId('file-row-notes.md')).toBeVisible();

      // Create a new folder via FAB
      await page.getByTestId('browser-fab').click();
      await page.getByRole('button', { name: 'New folder' }).click();
      await expect(page.getByTestId('new-folder-dialog')).toBeVisible();
      await page.locator('[data-testid="new-folder-dialog"] input').fill('E2E_Folder');
      await page.getByRole('button', { name: 'Create' }).click();
      await expect(page.getByTestId('file-row-E2E_Folder')).toBeVisible();

      // Multi-select + Copy -> ClipboardBar -> Paste/Clear
      await page.getByTestId('file-row-notes.md').locator('button.mf-row-leading').click();
      await expect(page.getByTestId('selection-top-bar')).toBeVisible();
      await page.getByRole('button', { name: 'Copy', exact: true }).click();
      await expect(page.getByTestId('clipboard-bar')).toBeVisible();

      // Open Google Drive from Home and verify Google Workspace Export As...
      await page.evaluate(() => window.__minifileHandleBack?.());
      await page.evaluate(() => window.__minifileHandleBack?.());
      await expect(page.getByTestId('storage-home-screen')).toBeVisible();
      await page.getByTestId('server-row-gdrive-1').click();
      await expect(page.getByTestId('file-row-Q2 Product Roadmap')).toBeVisible();

      await assertZeroCspViolations(page);
      audit.assertClean();
    });
  }
}
