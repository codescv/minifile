import { expect, test } from '@playwright/test';
import { assertZeroCspViolations, attachStrictSecurityAudit } from './helpers.js';

test('Gallery Lens, Media Viewer & Photo/Video Editor (Dark 390x844)', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const audit = await attachStrictSecurityAudit(page);

  await page.goto('/?platform=android&theme=dark');
  await expect(page.getByTestId('recent-media-strip')).toBeVisible();

  // Open Gallery Library via Recent Media Strip "See all"
  await page.locator('[data-testid="recent-media-strip"] button:has-text("See all")').click();
  await expect(page.getByTestId('gallery-screen')).toBeVisible();
  await expect(page.getByTestId('media-grid')).toBeVisible();

  // Switch Group By to Place via GalleryGroupSheet
  await page.getByTestId('gallery-group-btn').click();
  await expect(page.getByTestId('gallery-group-sheet')).toBeVisible();
  await page.getByRole('button', { name: 'Place', exact: true }).click();
  await page.keyboard.press('Escape');

  // Open first photo in MediaViewerScreen, then open MediaEditorScreen
  await page.locator('[data-testid="media-grid"] button.mf-media-cell').first().click();
  await expect(page.getByTestId('media-viewer-screen')).toBeVisible();

  await page.getByTestId('media-viewer-edit-btn').click();
  await expect(page.getByTestId('media-editor-screen')).toBeVisible();
  await page.getByRole('button', { name: /Rotate 90/ }).click();
  await page.getByRole('button', { name: 'Save copy' }).click();
  await expect(page.getByTestId('media-viewer-screen')).toBeVisible();

  await assertZeroCspViolations(page);
  audit.assertClean();
});

test('iOS PhotoKit permission state + picker fallback (Light 844x390)', async ({ page }) => {
  await page.setViewportSize({ width: 844, height: 390 });
  const audit = await attachStrictSecurityAudit(page);

  await page.goto('/?platform=ios&theme=light&photoAuth=notDetermined');
  await expect(page.getByTestId('storage-home-screen')).toBeVisible();
  await page.locator('[data-testid="recent-media-strip"] button:has-text("See all")').click();
  await expect(page.getByTestId('photokit-permission-card')).toBeVisible();
  await page.getByRole('button', { name: 'Grant access' }).click();
  await expect(page.getByTestId('media-grid')).toBeVisible();

  await assertZeroCspViolations(page);
  audit.assertClean();
});
