import { expect, test } from '@playwright/test';
import { assertZeroCspViolations, attachStrictSecurityAudit } from './helpers.js';

test('Incoming Share sheet ("Save to Files"), ?spike=1 route & a11y landmarks', async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const audit = await attachStrictSecurityAudit(page);

  await page.goto('/?platform=android&theme=dark&share=1');
  await expect(page.getByTestId('save-shared-files-sheet')).toBeVisible();
  await expect(page.getByTestId('save-shared-files-sheet')).toContainText('unsafe item');

  // Rename incoming item and save
  const firstInput = page.locator('[data-testid="save-shared-files-sheet"] input').first();
  await firstInput.fill('renamed-share.jpg');
  await page.locator('[data-testid="save-shared-files-sheet"] button.mf-btn-primary').click();
  await expect(page.getByTestId('save-shared-files-sheet')).toHaveCount(0);

  // Accessibility landmarks & touch target minimums
  await expect(page.getByRole('navigation', { name: 'Main navigation' })).toBeVisible();
  const navBox = await page.getByTestId('nav-tab-browse').boundingBox();
  expect(navBox?.height ?? 0).toBeGreaterThanOrEqual(44);

  // Verify hidden ?spike=1 route exposes window.__minifileSpikeRerun()
  await page.goto('/?spike=1');
  await expect(page.getByTestId('stream-spike-screen')).toBeVisible();
  const hasRerun = await page.evaluate(() => typeof window.__minifileSpikeRerun === 'function');
  expect(hasRerun).toBe(true);
  await expect(page.getByTestId('spike-bridge_ping')).toContainText('PASS');

  await assertZeroCspViolations(page);
  audit.assertClean();
});
