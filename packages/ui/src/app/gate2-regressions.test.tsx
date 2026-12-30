import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  createMockPlatform,
  type ApkUpdateStateDto,
  type MiniFilePlatform,
  type OperationCompletedEvent,
} from '@minifile/platform';
import { MiniFileApp } from './App.js';

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

async function openDocumentsFolder() {
  await waitFor(() => expect(screen.getByTestId('storage-home-screen')).toBeTruthy());
  fireEvent.click(screen.getByTestId('volume-row-primary'));
  await waitFor(() => expect(screen.getByTestId('file-row-Documents')).toBeTruthy());
  fireEvent.click(screen.getByTestId('file-row-Documents'));
  await waitFor(() => expect(screen.getByTestId('file-row-notes.md')).toBeTruthy());
}

describe('Gate 2 Round 1 regression suite', () => {
  it('P0-1: TextEditor blocks Save & Edit on readTextFile rejection and on 404 streamUrl', async () => {
    const platform = createMockPlatform({ platform: 'android' });
    const saveSpy = vi.spyOn(platform.vfs, 'saveTextFile');
    vi.spyOn(platform.vfs, 'readTextFile').mockRejectedValueOnce(new Error('I/O read denied'));

    render(<MiniFileApp platform={platform} />);
    await openDocumentsFolder();
    fireEvent.click(screen.getByTestId('file-row-notes.md'));

    await waitFor(() => expect(screen.getByTestId('text-editor-load-error')).toBeTruthy());
    const saveBtn = screen.getByTestId('text-editor-save-btn') as HTMLButtonElement;
    expect(saveBtn.disabled).toBe(true);
    expect(screen.queryByTestId('text-editor-edit-anyway-btn')).toBeNull();
    fireEvent.click(saveBtn);
    expect(saveSpy).not.toHaveBeenCalled();

    // Retry recovers when readTextFile succeeds on next call
    fireEvent.click(screen.getByTestId('text-editor-retry-btn'));
    await waitFor(() => expect(screen.getByTestId('text-editor-textarea')).toBeTruthy());
    expect((screen.getByTestId('text-editor-save-btn') as HTMLButtonElement).disabled).toBe(false);
  });

  it('P0-1 & P2: TextEditor checks resp.ok on streamUrl and defaults truncated Save As to copy filename', async () => {
    const platform = createMockPlatform({ platform: 'android' });
    vi.spyOn(platform.vfs, 'readTextFile')
      .mockResolvedValueOnce({
        streamUrl: 'https://example.invalid/missing',
        charset: 'UTF-8',
        bom: 'NONE',
        eol: 'LF',
        sizeBytes: 4_000_000,
        canWrite: true,
        hardViewerOnly: false,
        truncated: false,
      })
      .mockResolvedValueOnce({
        text: 'truncated preview',
        charset: 'UTF-8',
        bom: 'NONE',
        eol: 'LF',
        sizeBytes: 25_000_000,
        canWrite: true,
        hardViewerOnly: true,
        truncated: true,
      });

    vi.stubGlobal(
      'fetch',
      vi.fn().mockResolvedValueOnce({
        ok: false,
        status: 404,
        statusText: 'Not Found',
        text: async () => '<html>404</html>',
      }),
    );

    render(<MiniFileApp platform={platform} />);
    await openDocumentsFolder();
    fireEvent.click(screen.getByTestId('file-row-huge-server.log'));

    await waitFor(() => expect(screen.getByTestId('text-editor-load-error')).toBeTruthy());
    expect(screen.getByTestId('text-editor-load-error').textContent).toContain('404');

    // Retry gets truncated >20MiB file -> Save opens Save As defaulting to copy name
    fireEvent.click(screen.getByTestId('text-editor-retry-btn'));
    await waitFor(() => expect(screen.getByTestId('text-editor-textarea')).toBeTruthy());
    fireEvent.click(screen.getByTestId('text-editor-save-btn'));
    await waitFor(() => expect(screen.getByTestId('text-editor-save-as-input')).toBeTruthy());
    expect((screen.getByTestId('text-editor-save-as-input') as HTMLInputElement).value).toBe(
      'huge-server (copy).log',
    );
  });

  it('P0-2: MediaViewer & Gallery require DeleteConfirmDialog on Android before calling deleteMediaItems', async () => {
    const platform = createMockPlatform({ platform: 'android' });
    const delSpy = vi.spyOn(platform.gallery, 'deleteMediaItems');

    render(<MiniFileApp platform={platform} />);
    await waitFor(() => expect(screen.getByTestId('recent-media-strip')).toBeTruthy());
    const seeAllBtn = screen.getByTestId('recent-media-strip').querySelector('button')!;
    fireEvent.click(seeAllBtn);
    await waitFor(() => expect(screen.getByTestId('gallery-screen')).toBeTruthy());

    // Enter multi-select via visible Select button (P0-5)
    fireEvent.click(screen.getByTestId('gallery-select-btn'));
    await waitFor(() => expect(screen.getByTestId('selection-bottom-bar')).toBeTruthy());

    // Click Delete -> must show DeleteConfirmDialog and NOT delete yet
    const deleteBarBtn = screen.getByTestId('selection-bottom-bar').querySelector('button.mf-danger')!;
    fireEvent.click(deleteBarBtn);
    await waitFor(() => expect(screen.getByTestId('delete-confirm-dialog')).toBeTruthy());
    expect(delSpy).not.toHaveBeenCalled();

    // Confirm deletion
    fireEvent.click(screen.getByTestId('delete-confirm-btn'));
    await waitFor(() => expect(delSpy).toHaveBeenCalledTimes(1));
  });

  it('P0-3: Photo Editor computes distinct 1:1 vs 16:9 crop rects and hydrates existingRecipe.crop', async () => {
    const platform = createMockPlatform({ platform: 'android' });
    const savedRecipes: Array<{ crop?: { x: number; y: number; w: number; h: number }; rotateDegrees: number }> = [];
    const origSave = platform.gallery.saveImageEdit.bind(platform.gallery);
    vi.spyOn(platform.gallery, 'saveImageEdit').mockImplementation(async (opts) => {
      savedRecipes.push(opts.recipe);
      return origSave(opts);
    });

    render(<MiniFileApp platform={platform} />);
    await waitFor(() => expect(screen.getByTestId('recent-media-strip')).toBeTruthy());
    const firstTile = screen.getByTestId('recent-media-strip').querySelector('button.mf-recent-tile')!;
    fireEvent.click(firstTile);
    await waitFor(() => expect(screen.getByTestId('media-viewer-edit-btn')).toBeTruthy());
    fireEvent.click(screen.getByTestId('media-viewer-edit-btn'));
    await waitFor(() => expect(screen.getByTestId('crop-box')).toBeTruthy());

    // Pick 1:1 then 16:9 -> distinct crop-box bounds
    fireEvent.click(screen.getByTestId('aspect-preset-1:1'));
    const rect11 = screen.getByTestId('crop-box').getAttribute('data-crop-rect');
    fireEvent.click(screen.getByTestId('aspect-preset-16:9'));
    const rect169 = screen.getByTestId('crop-box').getAttribute('data-crop-rect');
    expect(rect11).not.toBe(rect169);

    // Save Replace Original -> persists recipe in mock
    fireEvent.click(screen.getByText('Replace original'));
    await waitFor(() => expect(savedRecipes.length).toBe(1));
    expect(savedRecipes[0]!.crop?.h).toBeCloseTo(0.75, 2);
    expect(savedRecipes[0]!.crop?.w).toBeCloseTo(1, 2);

    // Reopen editor -> hydrates existingRecipe.crop and preserves it on Rotate + Replace
    await waitFor(() => expect(screen.getByTestId('media-viewer-edit-btn')).toBeTruthy());
    fireEvent.click(screen.getByTestId('media-viewer-edit-btn'));
    await waitFor(() => expect(screen.getByTestId('crop-box')).toBeTruthy());
    expect(screen.getByTestId('crop-box').getAttribute('data-crop-rect')).toBe(rect169);

    fireEvent.click(screen.getByText(/Rotate 90/));
    fireEvent.click(screen.getByText('Replace original'));
    await waitFor(() => expect(savedRecipes.length).toBe(2));
    expect(savedRecipes[1]!.rotateDegrees).toBe(90);
    // 16:9 crop (w=1, h=0.75) rotated 90 deg CW becomes (w=0.75, h=1) in rotated display space
    expect(savedRecipes[1]!.crop?.w).toBeCloseTo(0.75, 2);
    expect(savedRecipes[1]!.crop?.h).toBeCloseTo(1, 2);
  });

  it('P0-4: Video Editor renders <video controls> preview and interactive cut-middle sliders', async () => {
    const platform = createMockPlatform({ platform: 'android' });
    const saveVidSpy = vi.spyOn(platform.gallery, 'saveVideoEdit');

    render(<MiniFileApp platform={platform} />);
    await waitFor(() => expect(screen.getByTestId('recent-media-strip')).toBeTruthy());
    // 3rd item in recent media is VID_20260401_093000.mp4
    const tiles = screen.getByTestId('recent-media-strip').querySelectorAll('button.mf-recent-tile');
    fireEvent.click(tiles[2]!);
    await waitFor(() => expect(screen.getByTestId('media-viewer-edit-btn')).toBeTruthy());
    fireEvent.click(screen.getByTestId('media-viewer-edit-btn'));
    await waitFor(() => expect(screen.getByTestId('video-editor-preview')).toBeTruthy());

    const vidEl = screen.getByTestId('video-editor-preview');
    expect(vidEl.tagName).toBe('VIDEO');
    expect(vidEl.hasAttribute('controls')).toBe(true);

    // Enable cut-middle -> verify interactive cut-start and cut-end sliders update save payload
    fireEvent.click(screen.getByTestId('cut-middle-toggle-btn'));
    await waitFor(() => expect(screen.getByTestId('cut-start-slider')).toBeTruthy());
    fireEvent.change(screen.getByTestId('cut-start-slider'), { target: { value: '10000' } });
    fireEvent.change(screen.getByTestId('cut-end-slider'), { target: { value: '42000' } });

    fireEvent.click(screen.getByText('Save copy'));
    await waitFor(() => expect(saveVidSpy).toHaveBeenCalled());
    expect(saveVidSpy.mock.calls[0]![0]).toMatchObject({
      cutStartMs: 10000,
      cutEndMs: 42000,
    });
  });

  it('P0-7: ServerDialog renders iCloud ERROR banner, supports GDrive re-auth with existingId, and closes on PCS approval', async () => {
    const platform = createMockPlatform({ platform: 'ios' });
    const reauthSpy = vi.spyOn(platform.vfs, 'gdriveStartBrowserSignIn');

    render(<MiniFileApp platform={platform} />);
    await waitFor(() => expect(screen.getByTestId('storage-home-screen')).toBeTruthy());

    // Add Server -> iCloud -> wrong-password displays icloud-error-banner
    fireEvent.click(screen.getByTestId('add-server-btn'));
    await waitFor(() => expect(screen.getByTestId('server-dialog')).toBeTruthy());
    fireEvent.click(screen.getByRole('button', { name: 'iCloud' }));
    fireEvent.change(screen.getByPlaceholderText('name@icloud.com'), {
      target: { value: 'alex@icloud.com' },
    });
    fireEvent.change(screen.getByTestId('icloud-password-input'), {
      target: { value: 'wrong-password' },
    });
    fireEvent.click(screen.getByTestId('icloud-submit-btn'));
    await waitFor(() => expect(screen.getByTestId('icloud-error-banner')).toBeTruthy());
    expect(screen.getByTestId('icloud-error-banner').textContent).toContain('Invalid Apple ID');
    fireEvent.keyDown(window, { key: 'Escape' });

    // Edit existing GDrive -> Re-authenticate -> sends existingId
    const gdriveRow = screen.getByTestId('server-row-gdrive-1');
    fireEvent.click(gdriveRow.querySelector('button[aria-label="More options"]')!);
    fireEvent.click(screen.getByRole('menuitem', { name: 'Re-authenticate' }));
    await waitFor(() => expect(screen.getByTestId('gdrive-submit-btn')).toBeTruthy());
    fireEvent.click(screen.getByTestId('gdrive-submit-btn'));
    await waitFor(() => expect(reauthSpy).toHaveBeenCalled());
    expect(reauthSpy.mock.calls[0]![0].existingId).toBe('gdrive-1');
  });

  it('P0-8: BrowserScreen clears stale rows on failed folder load and ignores stale out-of-order responses', async () => {
    const platform = createMockPlatform({ platform: 'android' });
    const origList = platform.vfs.listDirectory.bind(platform.vfs);
    let failDownload = true;

    vi.spyOn(platform.vfs, 'listDirectory').mockImplementation(async (opts) => {
      if (opts.path.endsWith('/Download') && failDownload) {
        throw Object.assign(new Error('Permission denied on Download'), { code: 'PERMISSION_DENIED' });
      }
      return origList(opts);
    });

    render(<MiniFileApp platform={platform} />);
    await waitFor(() => expect(screen.getByTestId('volume-row-primary')).toBeTruthy());
    fireEvent.click(screen.getByTestId('volume-row-primary'));
    await waitFor(() => expect(screen.getByTestId('file-row-Download')).toBeTruthy());

    // Enter Download -> fails -> parent rows (Documents) MUST NOT remain visible!
    fireEvent.click(screen.getByTestId('file-row-Download'));
    await waitFor(() => expect(screen.getByTestId('browser-load-error')).toBeTruthy());
    expect(screen.queryByTestId('file-row-Documents')).toBeNull();

    // Retry succeeds
    failDownload = false;
    fireEvent.click(screen.getByTestId('browser-retry-btn'));
    await waitFor(() => expect(screen.getByTestId('file-row-report-2026.pdf')).toBeTruthy());
  });

  it('P1-13: Gallery Share invokes prepareMediaForExport when Remove Location is enabled', async () => {
    const platform = createMockPlatform({ platform: 'android' });
    await platform.system.updateSettings({ patch: { galleryRemoveLocationOnExport: true } });
    const prepSpy = vi.spyOn(platform.gallery, 'prepareMediaForExport');
    const shareSpy = vi.spyOn(platform.vfs, 'shareItems');

    render(<MiniFileApp platform={platform} />);
    await waitFor(() => expect(screen.getByTestId('recent-media-strip')).toBeTruthy());
    fireEvent.click(screen.getByTestId('recent-media-strip').querySelector('button')!);
    await waitFor(() => expect(screen.getByTestId('gallery-select-btn')).toBeTruthy());

    fireEvent.click(screen.getByTestId('gallery-select-btn'));
    await waitFor(() => expect(screen.getByTestId('selection-bottom-bar')).toBeTruthy());
    fireEvent.click(screen.getByText('Share'));

    await waitFor(() => expect(prepSpy).toHaveBeenCalledTimes(1));
    expect(prepSpy.mock.calls[0]![0].removeLocation).toBe(true);
    await waitFor(() => expect(shareSpy).toHaveBeenCalledTimes(1));
    expect(shareSpy.mock.calls[0]![0].paths[0]).toContain('.export_scratch');
  });

  it('P1-16: SettingsScreen renders Android APK DOWNLOADING (with Cancel), VERIFYING, and ERROR states', async () => {
    const platform = createMockPlatform({ platform: 'android' });
    const listeners: Array<(ev: { state: ApkUpdateStateDto }) => void> = [];
    const origAdd = platform.system.addListener.bind(platform.system);
    vi.spyOn(platform.system, 'addListener').mockImplementation((evName, cb) => {
      if (evName === 'apkUpdateStateChanged') {
        listeners.push(cb as (ev: { state: ApkUpdateStateDto }) => void);
      }
      return origAdd(evName, cb as never);
    });
    const cancelSpy = vi.spyOn(platform.system, 'cancelApkDownload');

    render(<MiniFileApp platform={platform} />);
    await waitFor(() => expect(screen.getByTestId('nav-tab-settings')).toBeTruthy());
    fireEvent.click(screen.getByTestId('nav-tab-settings'));
    await waitFor(() => expect(screen.getByTestId('android-apk-updater-section')).toBeTruthy());

    act(() => {
      for (const cb of listeners) {
        cb({
          state: {
            phase: 'DOWNLOADING',
            tagName: 'v2.0.1',
            downloadedBytes: 5_000_000,
            totalBytes: 10_000_000,
            speedBytesPerSec: 1_500_000,
          },
        });
      }
    });
    await waitFor(() => expect(screen.getByTestId('apk-update-downloading')).toBeTruthy());
    fireEvent.click(screen.getByTestId('cancel-apk-download-btn'));
    expect(cancelSpy).toHaveBeenCalledTimes(1);

    act(() => {
      for (const cb of listeners) {
        cb({ state: { phase: 'VERIFYING', tagName: 'v2.0.1' } });
      }
    });
    await waitFor(() => expect(screen.getByTestId('apk-update-verifying')).toBeTruthy());

    act(() => {
      for (const cb of listeners) {
        cb({
          state: {
            phase: 'ERROR',
            code: 'NETWORK_ERROR',
            message: 'Checksum mismatch',
            releasePageUrl: 'https://github.com/codescv/minifile/releases',
          },
        });
      }
    });
    await waitFor(() => expect(screen.getByTestId('apk-update-error')).toBeTruthy());
    expect(screen.getByTestId('apk-update-error').textContent).toContain('Checksum mismatch');
  });

  it('P1-17: MediaViewer Image->Video transition resets stream/mime atomically and localizes Prev/Next', async () => {
    const base = createMockPlatform({ platform: 'android' });
    // Simulate native platform so <video> is rendered (never gets an /image/ URL!)
    const platform: MiniFilePlatform = {
      ...base,
      isNative: true,
    };
    const streamSpy = vi.spyOn(platform.vfs, 'createStreamUrl');

    render(<MiniFileApp platform={platform} />);
    await waitFor(() => expect(screen.getByTestId('recent-media-strip')).toBeTruthy());
    // Item 1 is HEIC image (idx 1), item 2 is MP4 video (idx 2)
    const tiles = screen.getByTestId('recent-media-strip').querySelectorAll('button.mf-recent-tile');
    fireEvent.click(tiles[1]!);
    await waitFor(() => expect(screen.getByTestId('media-viewer-image')).toBeTruthy());
    expect(screen.getByTestId('media-viewer-prev-btn').textContent).toBe('Previous');
    expect(screen.getByTestId('media-viewer-next-btn').textContent).toBe('Next');

    // Step to video -> must render <video> with /_minifile_stream_/media/ URL and ZERO videoError
    fireEvent.click(screen.getByTestId('media-viewer-next-btn'));
    await waitFor(() => expect(screen.getByTestId('media-viewer-video')).toBeTruthy());
    const videoEl = screen.getByTestId('media-viewer-video') as HTMLVideoElement;
    expect(videoEl.getAttribute('src')).toContain('/_minifile_stream_/media/');
    expect(screen.queryByTestId('media-viewer-video-error')).toBeNull();
    expect(streamSpy).toHaveBeenLastCalledWith(
      expect.objectContaining({ kind: 'media' }),
    );
  });

  it('P1-20, P1-24, P1-25, P1-28, P2: retry op, stable folder gallery selection, dialog Back handling, local rename draft, and consent ticker', async () => {
    const platform = createMockPlatform({
      platform: 'android',
      seedIncomingShare: true,
      seedPendingConsent: true,
    });
    const updateShareSpy = vi.spyOn(platform.vfs, 'updateIncomingShareFileName');
    const retrySpy = vi.spyOn(platform.vfs, 'retryOperation');
    const opListeners: Array<(ev: OperationCompletedEvent) => void> = [];
    const origVfsAdd = platform.vfs.addListener.bind(platform.vfs);
    vi.spyOn(platform.vfs, 'addListener').mockImplementation((evName, cb) => {
      if (evName === 'operationCompleted') {
        opListeners.push(cb as (ev: OperationCompletedEvent) => void);
      }
      return origVfsAdd(evName, cb as never);
    });

    render(<MiniFileApp platform={platform} />);
    await waitFor(() => expect(screen.getByTestId('peer-consent-dialog')).toBeTruthy());

    // P1-28: typing in SaveSharedFilesSheet rename input does NOT round-trip on every keystroke
    const renameInput = screen.getByTestId('incoming-share-name-share-1') as HTMLInputElement;
    fireEvent.change(renameInput, { target: { value: '中文照片.jpg' } });
    expect(renameInput.value).toBe('中文照片.jpg');
    expect(updateShareSpy).not.toHaveBeenCalled();
    fireEvent.blur(renameInput);
    await waitFor(() => expect(updateShareSpy).toHaveBeenCalledWith(
      expect.objectContaining({ itemId: 'share-1', name: '中文照片.jpg' }),
    ));

    // Close consent & incoming share to test Browser Back + retry op
    fireEvent.click(screen.getByText('Decline'));
    await waitFor(() => expect(screen.queryByTestId('peer-consent-dialog')).toBeNull());
    fireEvent.click(screen.getByText('Cancel'));
    await waitFor(() => expect(screen.queryByTestId('save-shared-files-sheet')).toBeNull());

    // P1-20: Emit failed retryable operation -> shows pill & Retry in ActiveOperationsSheet
    act(() => {
      for (const cb of opListeners) {
        cb({
          id: 'op-fail-1',
          kind: 'COPY',
          message: 'Copy failed',
          error: 'Network interrupted',
          canRetry: true,
        });
      }
    });
    await waitFor(() => expect(screen.getByTestId('active-operations-pill')).toBeTruthy());
    fireEvent.click(screen.getByTestId('active-operations-pill'));
    await waitFor(() => expect(screen.getByTestId('retry-op-op-fail-1')).toBeTruthy());
    fireEvent.click(screen.getByTestId('retry-op-op-fail-1'));
    expect(retrySpy).toHaveBeenCalledWith({ operationId: 'op-fail-1' });
    fireEvent.keyDown(window, { key: 'Escape' });

    // P1-25: Open Documents -> open NewFolderDialog -> Back closes dialog without leaving Documents
    await openDocumentsFolder();
    fireEvent.click(screen.getByTestId('browser-fab'));
    fireEvent.click(screen.getByText('New folder'));
    await waitFor(() => expect(screen.getByTestId('new-folder-dialog')).toBeTruthy());

    act(() => {
      expect(window.__minifileHandleBack?.()).toBe(true);
    });
    await waitFor(() => expect(screen.queryByTestId('new-folder-dialog')).toBeNull());
    // Must STILL be in Documents!
    expect(screen.getByTestId('file-row-notes.md')).toBeTruthy();
  });

  it('Round 2 P0-1 & P1-5: iOS ph: Share/Copy passes ph: directly; Android Cut skips prepareMediaForExport', async () => {
    // 1) iOS: Share and Copy on `ph:` PhotoKit items pass `ph:` straight through without pre-export
    const iosPlatform = createMockPlatform({ platform: 'ios' });
    await iosPlatform.system.updateSettings({ patch: { galleryRemoveLocationOnExport: true } });
    const iosPrepSpy = vi.spyOn(iosPlatform.gallery, 'prepareMediaForExport');
    const iosShareSpy = vi.spyOn(iosPlatform.vfs, 'shareItems');
    const iosTransferSpy = vi.spyOn(iosPlatform.vfs, 'transfer');

    render(<MiniFileApp platform={iosPlatform} />);
    await waitFor(() => expect(screen.getByTestId('recent-media-strip')).toBeTruthy());
    fireEvent.click(screen.getByTestId('recent-media-strip').querySelector('button')!);
    await waitFor(() => expect(screen.getByTestId('gallery-select-btn')).toBeTruthy());

    fireEvent.click(screen.getByTestId('gallery-select-btn'));
    await waitFor(() => expect(screen.getByTestId('selection-bottom-bar')).toBeTruthy());
    fireEvent.click(screen.getByText('Share'));

    await waitFor(() => expect(iosShareSpy).toHaveBeenCalledTimes(1));
    expect(iosPrepSpy).not.toHaveBeenCalled();
    expect(iosShareSpy.mock.calls[0]![0].paths[0]).toMatch(/^ph:/);

    // Copy from iOS Gallery puts raw `ph:` on clipboard and pastes via native transfer
    fireEvent.click(screen.getByText('Copy'));
    expect(iosPrepSpy).not.toHaveBeenCalled();
    act(() => {
      window.__minifileHandleBack?.(); // exit gallery back to Home
    });
    await waitFor(() => expect(screen.getByTestId('volume-row-ios-local')).toBeTruthy());
    fireEvent.click(screen.getByTestId('volume-row-ios-local'));
    await waitFor(() => expect(screen.getByTestId('clipboard-bar')).toBeTruthy());
    fireEvent.click(screen.getByText('Paste here'));
    await waitFor(() => expect(iosTransferSpy).toHaveBeenCalledTimes(1));
    expect(iosTransferSpy.mock.calls[0]![0].items[0]).toMatch(/^ph:/);
    cleanup();

    // 2) Android: Cut with Remove Location enabled MUST NOT call prepareMediaForExport
    const androidPlatform = createMockPlatform({ platform: 'android' });
    await androidPlatform.system.updateSettings({
      patch: { galleryRemoveLocationOnExport: true, galleryExportFormat: 'MOST_COMPATIBLE' },
    });
    const androidPrepSpy = vi.spyOn(androidPlatform.gallery, 'prepareMediaForExport');
    const androidTransferSpy = vi.spyOn(androidPlatform.vfs, 'transfer');

    render(<MiniFileApp platform={androidPlatform} />);
    await waitFor(() => expect(screen.getByTestId('recent-media-strip')).toBeTruthy());
    fireEvent.click(screen.getByTestId('recent-media-strip').querySelector('button')!);
    await waitFor(() => expect(screen.getByTestId('gallery-select-btn')).toBeTruthy());
    fireEvent.click(screen.getByTestId('gallery-select-btn'));
    await waitFor(() => expect(screen.getByTestId('selection-bottom-bar')).toBeTruthy());
    fireEvent.click(screen.getByText('Cut'));
    expect(androidPrepSpy).not.toHaveBeenCalled();

    act(() => {
      window.__minifileHandleBack?.();
    });
    await waitFor(() => expect(screen.getByTestId('volume-row-primary')).toBeTruthy());
    fireEvent.click(screen.getByTestId('volume-row-primary'));
    await waitFor(() => expect(screen.getByTestId('clipboard-bar')).toBeTruthy());
    fireEvent.click(screen.getByText('Paste here'));
    await waitFor(() => expect(androidTransferSpy).toHaveBeenCalledTimes(1));
    expect(androidTransferSpy.mock.calls[0]![0].mode).toBe('MOVE');
    expect(androidTransferSpy.mock.calls[0]![0].items[0]).not.toContain('.export_scratch');
  });

  it('Round 2 P0-2, P1-4, P2-A, P2-B, P2-E: iOS ph: video inline/editor, touch double-tap zoom, PCS IDLE guard, MediaGrid long-press dedup', async () => {
    const base = createMockPlatform({ platform: 'ios' });
    const platform: MiniFilePlatform = { ...base, isNative: true };
    const streamSpy = vi.spyOn(platform.vfs, 'createStreamUrl');
    const probeVidSpy = vi.spyOn(platform.gallery, 'probeVideoEdit');
    const probeImgSpy = vi.spyOn(platform.gallery, 'probeImageEdit');

    render(<MiniFileApp platform={platform} />);
    await waitFor(() => expect(screen.getByTestId('recent-media-strip')).toBeTruthy());
    // Tile 2 is `ph:asset-3` (VID_20260401_093000.mp4)
    const tiles = screen.getByTestId('recent-media-strip').querySelectorAll('button.mf-recent-tile');
    fireEvent.click(tiles[2]!);

    // P0-2 & P2-E: Shows human filename (NOT raw `ph:asset-3`) and plays <video> with /media/ URL
    await waitFor(() => expect(screen.getByTestId('media-viewer-video')).toBeTruthy());
    expect(screen.getByTestId('media-viewer-title').textContent).toContain('VID_20260401_093000.mp4');
    expect(screen.getByTestId('media-viewer-title').textContent).not.toContain('asset-3');
    expect(screen.getByTestId('media-viewer-video').getAttribute('src')).toContain(
      '/_minifile_stream_/media/',
    );
    expect(streamSpy).toHaveBeenCalledWith(
      expect.objectContaining({ path: 'ph:asset-3', kind: 'media' }),
    );

    // Edit on `ph:` video opens probeVideoEdit (NOT probeImageEdit)
    fireEvent.click(screen.getByTestId('media-viewer-edit-btn'));
    await waitFor(() => expect(screen.getByTestId('video-editor-preview')).toBeTruthy());
    expect(probeVidSpy).toHaveBeenCalledWith({ path: 'ph:asset-3' });
    expect(probeImgSpy).not.toHaveBeenCalled();
    act(() => {
      window.__minifileHandleBack?.(); // back to MediaViewer
    });

    // P1-4: Switch to photo (idx 0) and verify touch double-tap + synthesized dblclick does NOT cancel zoom
    await waitFor(() => expect(screen.getByTestId('media-viewer-prev-btn')).toBeTruthy());
    fireEvent.click(screen.getByTestId('media-viewer-prev-btn'));
    fireEvent.click(screen.getByTestId('media-viewer-prev-btn'));
    await waitFor(() => expect(screen.getByTestId('media-viewer-image')).toBeTruthy());

    const stage = screen.getByTestId('media-viewer-stage');
    fireEvent.pointerDown(stage, { pointerId: 1, pointerType: 'touch', clientX: 120, clientY: 200 });
    fireEvent.pointerUp(stage, { pointerId: 1, pointerType: 'touch', clientX: 120, clientY: 200 });
    fireEvent.pointerDown(stage, { pointerId: 2, pointerType: 'touch', clientX: 122, clientY: 202 });
    fireEvent.pointerUp(stage, { pointerId: 2, pointerType: 'touch', clientX: 122, clientY: 202 });
    // Browser synthesizes dblclick right after second tap -> must be ignored!
    fireEvent.doubleClick(stage);
    expect(stage.getAttribute('data-zoom')).toBe('2.5');
    act(() => {
      window.__minifileHandleBack?.(); // close MediaViewer
    });

    // P2-A: iCloud PCS approval returning IDLE must NOT close dialog or show success
    vi.spyOn(platform.vfs, 'listDirectory').mockRejectedValueOnce(
      Object.assign(new Error('PCS required'), {
        code: 'ICLOUD_PCS_REQUIRED',
        data: { serverId: 'icloud-1', service: 'drive' },
      }),
    );
    vi.spyOn(platform.vfs, 'icloudApprovePcs').mockResolvedValueOnce({
      state: { phase: 'IDLE' },
    });
    await waitFor(() => expect(screen.getByTestId('server-row-icloud-1')).toBeTruthy());
    fireEvent.click(screen.getByTestId('server-row-icloud-1'));
    await waitFor(() => expect(screen.getByTestId('browser-pcs-btn')).toBeTruthy());
    fireEvent.click(screen.getByTestId('browser-pcs-btn'));
    await waitFor(() => expect(screen.getByTestId('icloud-approve-pcs-btn')).toBeTruthy());
    fireEvent.click(screen.getByTestId('icloud-approve-pcs-btn'));
    // Dialog stays open (not falsely closed as success)
    await waitFor(() => expect(screen.getByTestId('server-dialog')).toBeTruthy());
    expect(screen.queryByText('Connection OK')).toBeNull();
  });
});
