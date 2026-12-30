import { expect, test, type Page } from '@playwright/test';
import { assertZeroCspViolations, attachStrictSecurityAudit } from './helpers.js';

/**
 * Verifies the currently open `[role="menu"]` is portaled to `document.body`,
 * fits entirely inside the viewport without ancestor clipping, and that every
 * menuitem center point hits the menuitem itself (zero occlusion by cards,
 * bottom nav bar, FAB, or overlays).
 */
async function assertOpenMenuUnclippedAndHittable(
  page: Page,
  { menuSelector = '[role="menu"]', itemSelector = '[role="menuitem"]' } = {},
) {
  const menu = page.locator(menuSelector);
  await expect(menu).toBeVisible();

  const report = await page.evaluate(
    ({ menuSel, itemSel }) => {
      const menuEl = document.querySelector(menuSel) as HTMLElement | null;
      if (!menuEl) return { ok: false, reason: 'menu missing' };

      const inBodyPortal =
        menuEl.parentElement?.classList.contains('mf-menu-layer') &&
        menuEl.parentElement.parentElement === document.body;

      const vw = window.innerWidth;
      const vh = window.innerHeight;
      const rect = menuEl.getBoundingClientRect();
      const withinViewport =
        rect.width > 0 &&
        rect.height > 0 &&
        rect.left >= 0 &&
        rect.top >= 0 &&
        rect.right <= vw + 0.5 &&
        rect.bottom <= vh + 0.5;

      const items = Array.from(menuEl.querySelectorAll<HTMLButtonElement>(itemSel));
      const itemChecks = items.map((item) => {
        item.scrollIntoView({ block: 'nearest' });
        const r = item.getBoundingClientRect();
        const cx = r.left + r.width / 2;
        const cy = r.top + r.height / 2;
        const hit = document.elementFromPoint(cx, cy);
        const hitMatches = hit !== null && (hit === item || item.contains(hit));
        const inMenu =
          r.top >= rect.top - 1 &&
          r.bottom <= rect.bottom + 1 &&
          r.left >= rect.left - 1 &&
          r.right <= rect.right + 1;
        const inViewport = r.top >= 0 && r.bottom <= vh + 0.5 && r.left >= 0 && r.right <= vw + 0.5;
        return {
          label: item.textContent?.trim() ?? '',
          disabled: item.disabled,
          hitMatches,
          hitTag: hit ? `${hit.tagName}.${hit.className}` : 'null',
          inMenu,
          inViewport,
        };
      });

      return {
        ok: Boolean(
          inBodyPortal &&
            withinViewport &&
            itemChecks.length > 0 &&
            itemChecks.every((c) => c.hitMatches && c.inMenu && c.inViewport),
        ),
        inBodyPortal,
        withinViewport,
        placement: menuEl.dataset.placement ?? null,
        rect: { top: rect.top, left: rect.left, right: rect.right, bottom: rect.bottom, height: rect.height },
        viewport: { vw, vh },
        itemChecks,
      };
    },
    { menuSel: menuSelector, itemSel: itemSelector },
  );

  expect(report, JSON.stringify(report, null, 2)).toMatchObject({
    ok: true,
    inBodyPortal: true,
    withinViewport: true,
  });
  return report;
}

const VIEWPORTS = [
  { name: 'portrait', width: 390, height: 844 },
  { name: 'landscape', width: 844, height: 390 },
] as const;

for (const vp of VIEWPORTS) {
  test(`Overflow menus are never clipped or occluded (${vp.name})`, async ({ page }) => {
    await page.setViewportSize({ width: vp.width, height: vp.height });
    const audit = await attachStrictSecurityAudit(page);

    await page.goto('/?platform=android&theme=light');
    await expect(page.getByTestId('storage-home-screen')).toBeVisible();

    // 1. StorageHomeScreen -> Recent Favorites (inside .mf-card, near bottom of screen)
    const favRow = page.getByTestId('favorite-row-fav-docs');
    await favRow.scrollIntoViewIfNeeded();
    await favRow.locator('button[aria-label="More options"]').click();
    const favMenuReport = await assertOpenMenuUnclippedAndHittable(page);
    expect(favMenuReport.itemChecks?.length).toBe(5);

    // Dismiss via backdrop without accidentally opening the favorite folder
    await page.getByTestId('overflow-menu-backdrop').click({ position: { x: 16, y: 16 } });
    await expect(page.locator('[role="menu"]')).toHaveCount(0);
    await expect(page.getByTestId('storage-home-screen')).toBeVisible();

    // Re-open Recent Favorites menu and click Rename to verify full interaction
    await favRow.locator('button[aria-label="More options"]').click();
    await assertOpenMenuUnclippedAndHittable(page);
    await page.getByRole('menuitem', { name: 'Rename' }).click();
    await expect(page.getByRole('dialog', { name: 'Rename' })).toBeVisible();
    await page.keyboard.press('Escape');
    await expect(page.getByRole('dialog', { name: 'Rename' })).toHaveCount(0);

    // 2. StorageHomeScreen -> Servers card (inside .mf-card)
    const serverRow = page.getByTestId('server-row-gdrive-1');
    await serverRow.scrollIntoViewIfNeeded();
    await serverRow.locator('button[aria-label="More options"]').click();
    await assertOpenMenuUnclippedAndHittable(page);
    await page.keyboard.press('Escape');
    await expect(page.locator('[role="menu"]')).toHaveCount(0);

    // 3. FavoritesScreen overlay (z-index 40, inside .mf-card)
    await page.getByTestId('see-all-favorites-btn').click();
    await expect(page.getByTestId('favorites-screen')).toBeVisible();
    const overlayFavMenus = page
      .getByTestId('favorites-screen')
      .locator('button[aria-label="More options"]');
    const favCount = await overlayFavMenus.count();
    await overlayFavMenus.nth(favCount - 1).click();
    await assertOpenMenuUnclippedAndHittable(page);
    await page.evaluate(() => window.__minifileHandleBack?.()); // closes menu first
    await expect(page.locator('[role="menu"]')).toHaveCount(0);
    await expect(page.getByTestId('favorites-screen')).toBeVisible();
    await page.evaluate(() => window.__minifileHandleBack?.()); // closes FavoritesScreen
    await expect(page.getByTestId('favorites-screen')).toHaveCount(0);

    // 4. BrowserScreen -> TopAppBar, FileListItem row, and SelectionBottomBar (pinned at bottom!)
    await page.getByTestId('volume-row-primary').click();
    await expect(page.getByTestId('browser-screen')).toBeVisible();

    // TopAppBar OverflowMenu
    await page
      .getByTestId('browser-screen')
      .locator('.mf-topbar button[aria-label="More"]')
      .click();
    await assertOpenMenuUnclippedAndHittable(page);
    await page.keyboard.press('Escape');

    // Bottom FileListItem row OverflowMenu
    const rowMenus = page
      .getByTestId('browser-screen')
      .locator('.mf-scroll-flush button[aria-haspopup="menu"]');
    const rowMenuCount = await rowMenus.count();
    expect(rowMenuCount).toBeGreaterThan(0);
    await rowMenus.nth(rowMenuCount - 1).scrollIntoViewIfNeeded();
    await rowMenus.nth(rowMenuCount - 1).click();
    await assertOpenMenuUnclippedAndHittable(page);
    await page.keyboard.press('Escape');

    // Browser FAB popup menu (portaled above FAB, closes on hardware Back without leaving folder)
    await page.getByTestId('browser-fab').click();
    const fabReport = await assertOpenMenuUnclippedAndHittable(page, {
      menuSelector: '.mf-menu-layer .mf-menu',
      itemSelector: '.mf-menu-item',
    });
    expect(fabReport.placement).toBe('above');
    await page.evaluate(() => window.__minifileHandleBack?.());
    await expect(page.locator('.mf-menu-layer .mf-menu')).toHaveCount(0);
    await expect(page.getByTestId('browser-screen')).toBeVisible();

    // SelectionBottomBar OverflowMenu (must flip ABOVE the bottom bar!)
    await page.getByTestId('file-row-Documents').locator('button.mf-row-leading').click();
    await expect(page.getByTestId('selection-bottom-bar')).toBeVisible();
    await page
      .getByTestId('selection-bottom-bar')
      .locator('button[aria-haspopup="menu"]')
      .click();
    const bottomBarReport = await assertOpenMenuUnclippedAndHittable(page);
    expect(bottomBarReport.placement).toBe('above');
    await page.keyboard.press('Escape');
    await page.evaluate(() => window.__minifileHandleBack?.()); // clear selection

    // 5. TransferScreen -> Nearby Peer row inside .mf-card (inside translated pager track!)
    await page.getByTestId('nav-tab-transfer').click();
    const peerRow = page.getByTestId('peer-row-peer-other-phone');
    await expect(peerRow).toBeVisible();
    await peerRow.scrollIntoViewIfNeeded();
    await peerRow.locator('button[aria-label="More options"]').click();
    await assertOpenMenuUnclippedAndHittable(page);
    await page.keyboard.press('Escape');

    await assertZeroCspViolations(page);
    audit.assertClean();
  });
}
