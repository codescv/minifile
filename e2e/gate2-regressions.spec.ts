import { expect, test } from '@playwright/test';
import { assertZeroCspViolations, attachStrictSecurityAudit } from './helpers.js';

test('Gate 2 P0-1, P0-8, P1-25: TextEditor load-error guard, Browser failed/stale folder load, and local dialog Back handling', async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const audit = await attachStrictSecurityAudit(page);

  await page.goto('/?platform=android&theme=dark');
  await expect(page.getByTestId('storage-home-screen')).toBeVisible();
  await page.getByTestId('volume-row-primary').click();
  await expect(page.getByTestId('file-row-Documents')).toBeVisible();

  // P0-8: Inject Download failure -> parent rows MUST clear and error+retry MUST show
  await page.evaluate(() => {
    const plat = window.__minifilePlatform!;
    const orig = plat.vfs.listDirectory.bind(plat.vfs);
    (window as unknown as { __failDownload: boolean; __origList: typeof orig }).__failDownload = true;
    (window as unknown as { __origList: typeof orig }).__origList = orig;
    plat.vfs.listDirectory = async (opts) => {
      if (opts.path.endsWith('/Download') && (window as unknown as { __failDownload: boolean }).__failDownload) {
        throw Object.assign(new Error('Simulated Download access failure'), { code: 'PERMISSION_DENIED' });
      }
      return orig(opts);
    };
  });

  await page.getByTestId('file-row-Download').click();
  await expect(page.getByTestId('browser-load-error')).toBeVisible();
  await expect(page.getByTestId('file-row-Documents')).toHaveCount(0);

  // Restore Download and verify Retry succeeds
  await page.evaluate(() => {
    (window as unknown as { __failDownload: boolean }).__failDownload = false;
  });
  await page.getByTestId('browser-retry-btn').click();
  await expect(page.getByTestId('file-row-report-2026.pdf')).toBeVisible();

  // Go back to root, enter Documents
  await page.evaluate(() => window.__minifileHandleBack?.());
  await expect(page.getByTestId('file-row-Documents')).toBeVisible();
  await page.getByTestId('file-row-Documents').click();
  await expect(page.getByTestId('file-row-notes.md')).toBeVisible();

  // P1-25: Open local NewFolderDialog -> Back closes dialog WITHOUT leaving Documents
  await page.getByTestId('browser-fab').click();
  await page.getByRole('button', { name: 'New folder' }).click();
  await expect(page.getByTestId('new-folder-dialog')).toBeVisible();
  const handled = await page.evaluate(() => window.__minifileHandleBack?.());
  expect(handled).toBe(true);
  await expect(page.getByTestId('new-folder-dialog')).toHaveCount(0);
  await expect(page.getByTestId('file-row-notes.md')).toBeVisible();

  // P0-5: Switch Browser to Grid view and verify pointer long-press (>450ms) enters multi-select without contextmenu
  await page.getByRole('button', { name: 'Grid', exact: true }).click();
  const gridTile = page.getByTestId('file-grid-notes.md');
  await expect(gridTile).toBeVisible();
  const box = (await gridTile.boundingBox())!;
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
  await page.mouse.down();
  await page.waitForTimeout(550);
  await page.mouse.up();
  await expect(page.getByTestId('selection-top-bar')).toBeVisible();
  await page.evaluate(() => window.__minifileHandleBack?.()); // clear selection
  await page.getByRole('button', { name: 'List', exact: true }).click();

  // P0-1: Inject readTextFile rejection -> Save MUST be disabled and saveTextFile MUST NOT be called
  await page.evaluate(() => {
    const plat = window.__minifilePlatform!;
    const origRead = plat.vfs.readTextFile.bind(plat.vfs);
    const origSave = plat.vfs.saveTextFile.bind(plat.vfs);
    (window as unknown as { __saveCount: number }).__saveCount = 0;
    let failOnce = true;
    plat.vfs.readTextFile = async (opts) => {
      if (failOnce) {
        failOnce = false;
        throw new Error('Disk read failure');
      }
      return origRead(opts);
    };
    plat.vfs.saveTextFile = async (opts) => {
      (window as unknown as { __saveCount: number }).__saveCount++;
      return origSave(opts);
    };
  });

  await page.getByTestId('file-row-notes.md').click();
  await expect(page.getByTestId('text-editor-load-error')).toBeVisible();
  await expect(page.getByTestId('text-editor-save-btn')).toBeDisabled();
  await expect(page.getByTestId('text-editor-edit-anyway-btn')).toHaveCount(0);
  expect(await page.evaluate(() => (window as unknown as { __saveCount: number }).__saveCount)).toBe(0);

  // Retry loads content cleanly
  await page.getByTestId('text-editor-retry-btn').click();
  await expect(page.getByTestId('text-editor-textarea')).toContainText('MiniFile v2.0.0');

  await assertZeroCspViolations(page);
  audit.assertClean();
});

test('Gate 2 P0-2, P0-3, P0-4, P0-5, P1-13, P1-17, P1-24: Gallery, Editor, Delete Confirm, Privacy Share & Stable Folder Scope', async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const audit = await attachStrictSecurityAudit(page);

  await page.goto('/?platform=android&theme=dark');
  await expect(page.getByTestId('storage-home-screen')).toBeVisible();

  // P1-24: Spy openGalleryScope count while selecting 3 items inside DCIM/Camera folder gallery
  await page.evaluate(() => {
    const plat = window.__minifilePlatform!;
    const origOpen = plat.gallery.openGalleryScope.bind(plat.gallery);
    const origPrep = plat.gallery.prepareMediaForExport.bind(plat.gallery);
    const origShare = plat.vfs.shareItems.bind(plat.vfs);
    const origDel = plat.gallery.deleteMediaItems.bind(plat.gallery);
    const w = window as unknown as {
      __galleryScopeCalls: number;
      __prepCalls: number;
      __lastPrepRemoveLoc: boolean;
      __delCalls: number;
      __shareCalls: number;
    };
    w.__galleryScopeCalls = 0;
    w.__prepCalls = 0;
    w.__lastPrepRemoveLoc = false;
    w.__delCalls = 0;
    w.__shareCalls = 0;
    plat.gallery.openGalleryScope = async (opts) => {
      w.__galleryScopeCalls++;
      return origOpen(opts);
    };
    plat.gallery.prepareMediaForExport = async (opts) => {
      w.__prepCalls++;
      w.__lastPrepRemoveLoc = opts.removeLocation;
      return origPrep(opts);
    };
    plat.vfs.shareItems = async (opts) => {
      w.__shareCalls++;
      return origShare(opts);
    };
    plat.gallery.deleteMediaItems = async (opts) => {
      w.__delCalls++;
      return origDel(opts);
    };
  });

  await page.getByTestId('quick-access-dcim').click();
  await expect(page.getByTestId('gallery-screen')).toBeVisible();
  await expect(page.getByTestId('media-grid')).toBeVisible();

  const initialCalls = await page.evaluate(
    () => (window as unknown as { __galleryScopeCalls: number }).__galleryScopeCalls,
  );

  // P0-5: Enter selection via visible Select button, tap 2 more cells -> openGalleryScope count MUST stay unchanged
  await page.getByTestId('gallery-select-btn').click();
  await expect(page.getByTestId('selection-top-bar')).toBeVisible();
  const cells = page.locator('[data-testid="media-grid"] button.mf-media-cell');
  await cells.nth(1).click();
  await cells.nth(2).click();
  const afterSelectCalls = await page.evaluate(
    () => (window as unknown as { __galleryScopeCalls: number }).__galleryScopeCalls,
  );
  expect(afterSelectCalls).toBe(initialCalls);

  // P1-13: Enable Remove Location via export options strip -> Share MUST call prepareMediaForExport(removeLocation: true)
  await page.getByTestId('gallery-export-options-strip').click();
  await page.getByRole('switch', { name: 'Remove location' }).click();
  await page.keyboard.press('Escape');
  await page.getByTestId('selection-bottom-bar').getByRole('button', { name: 'Share', exact: true }).click();
  await expect
    .poll(() => page.evaluate(() => (window as unknown as { __prepCalls: number }).__prepCalls))
    .toBeGreaterThanOrEqual(1);
  expect(
    await page.evaluate(
      () => (window as unknown as { __lastPrepRemoveLoc: boolean }).__lastPrepRemoveLoc,
    ),
  ).toBe(true);

  // P0-2: Delete in Gallery MUST open DeleteConfirmDialog and NOT delete until confirmed
  await page.getByTestId('selection-bottom-bar').getByRole('button', { name: 'Delete', exact: true }).click();
  await expect(page.getByTestId('delete-confirm-dialog')).toBeVisible();
  expect(await page.evaluate(() => (window as unknown as { __delCalls: number }).__delCalls)).toBe(0);
  await page.getByRole('button', { name: 'Cancel', exact: true }).click();
  await page.evaluate(() => window.__minifileHandleBack?.()); // clear selection

  // P1-17: Open Image (index 1, HEIC) -> click Next to Video (index 2, MP4) -> zero videoError, localized labels
  await cells.nth(1).click();
  await expect(page.getByTestId('media-viewer-screen')).toBeVisible();
  await expect(page.getByTestId('media-viewer-prev-btn')).toHaveText('Previous');
  await expect(page.getByTestId('media-viewer-next-btn')).toHaveText('Next');
  await page.getByTestId('media-viewer-next-btn').click();
  await expect(page.getByTestId('media-viewer-video-error')).toHaveCount(0);

  // P0-4: Edit Video -> real <video controls> preview + Cut-Middle sliders
  await page.getByTestId('media-viewer-edit-btn').click();
  await expect(page.getByTestId('video-editor-preview')).toBeVisible();
  await page.getByTestId('cut-middle-toggle-btn').click();
  await expect(page.getByTestId('cut-start-slider')).toBeVisible();
  await expect(page.getByTestId('cut-end-slider')).toBeVisible();
  await page.evaluate(() => window.__minifileHandleBack?.()); // discard dialog
  await page.getByRole('button', { name: 'Discard' }).click();

  // Go back from index 2 (MP4) to photo (index 0, JPG) -> P0-3 Photo Editor distinct crop presets + existingRecipe hydration
  await page.getByTestId('media-viewer-prev-btn').click();
  await page.getByTestId('media-viewer-prev-btn').click();
  await page.getByTestId('media-viewer-edit-btn').click();
  await expect(page.getByTestId('crop-box')).toBeVisible();

  await page.getByTestId('aspect-preset-1:1').click();
  const rect11 = await page.getByTestId('crop-box').getAttribute('data-crop-rect');
  await page.getByTestId('aspect-preset-16:9').click();
  const rect169 = await page.getByTestId('crop-box').getAttribute('data-crop-rect');
  expect(rect11).not.toBe(rect169);

  await page.getByRole('button', { name: 'Replace original' }).click();
  await expect(page.getByTestId('media-viewer-screen')).toBeVisible();

  // Reopen editor -> existingRecipe.crop MUST be hydrated
  await page.getByTestId('media-viewer-edit-btn').click();
  await expect(page.getByTestId('crop-box')).toHaveAttribute('data-crop-rect', rect169!);
  await page.evaluate(() => window.__minifileHandleBack?.());

  // P0-2: MediaViewer Delete MUST show DeleteConfirmDialog before calling deleteMediaItems
  await page.getByTestId('media-viewer-delete-btn').click();
  await expect(page.getByTestId('delete-confirm-dialog')).toBeVisible();
  expect(await page.evaluate(() => (window as unknown as { __delCalls: number }).__delCalls)).toBe(0);
  await page.getByTestId('delete-confirm-btn').click();
  await expect
    .poll(() => page.evaluate(() => (window as unknown as { __delCalls: number }).__delCalls))
    .toBe(1);

  await assertZeroCspViolations(page);
  audit.assertClean();
});

test('Gate 2 P0-6, P0-7, P1-10, P1-12, P1-18, P1-19, P2: PDF lazy/scroll/zoom/highlights, iCloud error/reauth, iOS Albums/Zero-Perm, Share Root, Consent ticker', async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const audit = await attachStrictSecurityAudit(page);

  await page.goto('/?platform=ios&theme=dark&consent=1');
  await expect(page.getByTestId('peer-consent-dialog')).toBeVisible();

  // P2: Consent countdown ticks down live
  const beforeCountdown = await page.getByTestId('consent-countdown').textContent();
  await page.waitForTimeout(1200);
  const afterCountdown = await page.getByTestId('consent-countdown').textContent();
  expect(afterCountdown).not.toBe(beforeCountdown);
  await page.getByRole('button', { name: 'Decline' }).click();

  // P0-7: iCloud ERROR banner shown on wrong password
  await page.getByTestId('add-server-btn').click();
  await expect(page.getByTestId('server-dialog')).toBeVisible();
  await page.getByRole('button', { name: 'iCloud', exact: true }).click();
  await page.getByPlaceholder('name@icloud.com').fill('alex@icloud.com');
  await page.getByTestId('icloud-password-input').fill('wrong-password');
  await page.getByTestId('icloud-submit-btn').click();
  await expect(page.getByTestId('icloud-error-banner')).toContainText('Invalid Apple ID');
  await page.keyboard.press('Escape');

  // P1-19: Transfer Share Root picker updates httpRoot & ftpRoot
  await page.getByTestId('nav-tab-transfer').click();
  await expect(page.getByTestId('share-root-row')).toBeVisible();
  await page.getByTestId('share-root-btn').click();
  await expect(page.getByTestId('share-root-dialog')).toBeVisible();
  await page.getByTestId('share-root-fav-fav-docs').click();
  await expect(page.getByTestId('share-root-btn')).toHaveText('Documents');

  // P1-10: iOS Gallery Albums view renders albums and drills in
  await page.getByTestId('nav-tab-browse').click();
  await page.locator('[data-testid="recent-media-strip"] button:has-text("See all")').click();
  await expect(page.getByTestId('gallery-screen')).toBeVisible();
  await page.getByTestId('gallery-group-btn').click();
  await page.getByRole('button', { name: 'Album', exact: true }).click();
  await page.keyboard.press('Escape');
  await expect(page.getByTestId('gallery-albums-grid')).toBeVisible();
  await page.getByTestId('album-card-album-favorites').click();
  await expect(page.getByTestId('media-grid')).toBeVisible();
  await page.evaluate(() => window.__minifileHandleBack?.()); // back to albums
  await expect(page.getByTestId('gallery-albums-grid')).toBeVisible();
  await page.evaluate(() => window.__minifileHandleBack?.()); // back to Home

  // P0-6 & P1-18: Open 40-page PDF -> lazy rendering (<< 40 imgs), point-coord highlights, continuous scroll on jump, zoom > 2x
  await page.getByTestId('volume-row-ios-local').click();
  await page.getByTestId('file-row-Documents').click();
  await page.getByTestId('file-row-spec-40pages.pdf').click();
  await expect(page.getByTestId('pdf-viewer-screen')).toBeVisible();
  await expect(page.getByTestId('pdf-page-img-0')).toBeVisible();

  const mountedCount = await page.locator('[data-testid^="pdf-page-img-"]').count();
  expect(mountedCount).toBeLessThan(12);

  // P0-6: Search "unified" -> highlight width ~50% (306/612 pt), NOT 0.08%
  await page.getByTestId('pdf-search-toggle-btn').click();
  await page.getByTestId('pdf-search-input').fill('unified');
  await page.getByTestId('pdf-search-submit-btn').click();
  const hl = page.getByTestId('pdf-highlight-0-0-0');
  await expect(hl).toBeVisible();
  const hlWidthPct = await hl.evaluate((el) => parseFloat((el as HTMLElement).style.width));
  expect(hlWidthPct).toBeGreaterThan(45);
  expect(hlWidthPct).toBeLessThan(55);

  // P1-18: Jump to page 25 -> continuous mode actually scrolls canvas down
  await page.getByTestId('pdf-page-indicator-btn').click();
  await page.getByTestId('pdf-jump-input').fill('25');
  await page.getByTestId('pdf-jump-go-btn').click();
  await expect
    .poll(() => page.getByTestId('pdf-canvas').evaluate((el) => el.scrollTop))
    .toBeGreaterThan(1000);

  // P1-18: Zoom to 3x -> page width scales far past old 540px ceiling
  for (let i = 0; i < 4; i++) {
    await page.getByTestId('pdf-zoom-in-btn').click();
  }
  const zoomedWidth = await page
    .getByTestId('pdf-page-box-0')
    .evaluate((el) => parseFloat(getComputedStyle(el).width));
  expect(zoomedWidth).toBeGreaterThan(900);

  // P1-12: iOS zero-permission picker immediately opens SendToDeviceSheet
  await page.goto('/?platform=ios&theme=light&photoAuth=notDetermined');
  await page.locator('[data-testid="recent-media-strip"] button:has-text("See all")').click();
  await page.getByTestId('zero-perm-picker-btn').click();
  await expect(page.getByTestId('send-to-device-sheet')).toBeVisible();

  await assertZeroCspViolations(page);
  audit.assertClean();
});
