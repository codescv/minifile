import { describe, expect, it } from 'vitest';
import { createMockPlatform } from './mock/mock-platform.js';

describe('createMockPlatform', () => {
  it('supports Android vs iOS capability switching and strictly gates APK updater on iOS', async () => {
    const android = createMockPlatform({ platform: 'android' });
    const ios = createMockPlatform({ platform: 'ios' });

    const aCaps = await android.system.getCapabilities();
    const iCaps = await ios.system.getCapabilities();

    expect(aCaps.platform).toBe('android');
    expect(aCaps.hasAndroidApkUpdater).toBe(true);
    expect(aCaps.hasNomediaTools).toBe(true);
    expect(aCaps.hasDynamicColor).toBe(true);

    expect(iCaps.platform).toBe('ios');
    expect(iCaps.hasAndroidApkUpdater).toBe(false);
    expect(iCaps.hasNativeFeedbackSheet).toBe(true);
    expect(iCaps.hasPhotoKitLibrary).toBe(true);
    expect(iCaps.hasHttpPinAuth).toBe(true);
    expect(iCaps.hasPdfTextSearch).toBe(true);
    expect(iCaps.hasNativePdfQuickLook).toBe(true);

    await expect(ios.system.checkApkUpdate({ force: true })).rejects.toThrow();
  });

  it('implements R2-4 directory windowing, LRU-4 snapshots, and getSnapshotPaths', async () => {
    const platform = createMockPlatform({ platform: 'android' });
    const { primaryBasePath } = await platform.vfs.listVolumes();
    const docsPath = `${primaryBasePath}/Documents`;

    const first = await platform.vfs.listDirectory({
      path: docsPath,
      includeHidden: false,
      limit: 2,
      offset: 0,
    });
    expect(first.items.length).toBe(2);
    expect(first.totalCount).toBeGreaterThan(2);
    expect(first.hasMore).toBe(true);

    const page2 = await platform.vfs.listDirectoryPage({
      snapshotId: first.snapshotId,
      offset: 2,
      limit: 2,
    });
    expect(page2.items.length).toBeGreaterThan(0);

    const allPaths = await platform.vfs.getSnapshotPaths({
      snapshotId: first.snapshotId,
      ranges: [{ start: 0, end: first.totalCount }],
    });
    expect(allPaths.paths.length).toBe(first.totalCount);

    await platform.vfs.releaseDirectorySnapshot({ snapshotId: first.snapshotId });
    const afterRelease = await platform.vfs.getSnapshotPaths({
      snapshotId: first.snapshotId,
      ranges: [{ start: 0, end: 2 }],
    });
    expect(afterRelease.paths).toEqual([]);
  });

  it('keeps hotspot passwords out of snapshots and serves them pull-only via revealHotspotPassword', async () => {
    const platform = createMockPlatform({ platform: 'android' });
    const { state } = await platform.transfer.startHotspotDirect({});
    expect(state.status).toBe('ACTIVE');
    expect(state.hasPassword).toBe(true);
    expect(state.wifiQrMatrix?.size).toBeGreaterThanOrEqual(21);
    expect('password' in (state as unknown as Record<string, unknown>)).toBe(false);

    const revealed = await platform.transfer.revealHotspotPassword({ source: 'HOST' });
    expect(revealed.password).toBeTruthy();
  });
});
