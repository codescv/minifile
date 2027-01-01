import { describe, expect, it } from 'vitest';
import type { BleAvailability, VfsNodeDto } from './contracts.js';
import {
  NEARBY_COPY_EN,
  buildBreadcrumbs,
  formatBytes,
  formatDuration,
  isArchiveFileName,
  isSameOrDescendantPath,
  isStrictDescendantPath,
  joinVfsChild,
  naturalCompare,
  nearbyAccessIssue,
  nearbyEmptyState,
  nearbyHeaderStatus,
  nearbyIssueActionLabel,
  nearbyIssueHint,
  nearbySearchingLabel,
  parentOfVfsPath,
  sortVfsNodes,
  transferEmptyState,
  uniqueName,
  validateFileName,
  validateTransferTarget,
} from './formatters.js';

function makeNode(
  name: string,
  opts?: { isDirectory?: boolean; size?: number; lastModifiedMs?: number },
): VfsNodeDto {
  return {
    path: `file:///tmp/${name}`,
    name,
    isDirectory: opts?.isDirectory ?? false,
    size: opts?.size ?? 0,
    lastModifiedMs: opts?.lastModifiedMs ?? 0,
    mimeType: opts?.isDirectory ? 'inode/directory' : 'text/plain',
    isHidden: name.startsWith('.'),
    canRead: true,
    canWrite: true,
    isSymlink: false,
    childCount: -1,
    hasNomedia: false,
  };
}

describe('formatters, sorting, path utilities & TransferTargetValidator', () => {
  it('orders folders first and applies natural numeric name order (UiModelsTest port)', () => {
    const entries = [
      makeNode('file10.txt', { size: 100 }),
      makeNode('alpha', { isDirectory: true }),
      makeNode('file2.txt', { size: 500 }),
      makeNode('beta', { isDirectory: true }),
    ];

    const sortedNameAsc = sortVfsNodes(entries, {
      by: 'NAME',
      ascending: true,
      foldersFirst: true,
    });
    expect(sortedNameAsc.map((n) => n.name)).toEqual(['alpha', 'beta', 'file2.txt', 'file10.txt']);

    const sortedSizeDesc = sortVfsNodes(entries, {
      by: 'SIZE',
      ascending: false,
      foldersFirst: true,
    });
    expect(sortedSizeDesc.map((n) => n.name)).toEqual(['beta', 'alpha', 'file2.txt', 'file10.txt']);

    expect(naturalCompare('img2.jpg', 'img10.jpg')).toBeLessThan(0);
    expect(naturalCompare('File01.txt', 'file1.txt')).toBeGreaterThan(0);
  });

  it('formats human bytes and media durations cleanly', () => {
    expect(formatBytes(-1)).toBe('—');
    expect(formatBytes(512)).toBe('512 B');
    expect(formatBytes(1536)).toBe('1.5 KB');
    expect(formatBytes(2 * 1024 * 1024)).toBe('2.0 MB');
    expect(formatDuration(0)).toBe('0:00');
    expect(formatDuration(62_500)).toBe('1:02');
    expect(formatDuration(3_661_000)).toBe('1:01:01');
  });

  it('validates filenames and builds unique names', () => {
    expect(validateFileName('').valid).toBe(false);
    expect(validateFileName('   ').valid).toBe(false);
    expect(validateFileName('..').valid).toBe(false);
    expect(validateFileName('a/b').valid).toBe(false);
    expect(validateFileName('bad:name', true).valid).toBe(false);
    expect(validateFileName('trailing.', true).valid).toBe(false);
    expect(validateFileName('good-file_01.txt', true).valid).toBe(true);

    expect(uniqueName('notes.md', ['notes.md', 'notes (1).md'])).toBe('notes (2).md');
    expect(uniqueName('New folder', ['new folder'], true, true)).toBe('New folder (1)');
  });

  it('enforces TransferTargetValidator self-move, cycle, read-only, and same-folder guards', () => {
    const dir = 'file:///storage/emulated/0/Documents';
    const sub = 'file:///storage/emulated/0/Documents/Work';
    const file = 'file:///storage/emulated/0/Documents/a.txt';
    const other = 'file:///storage/emulated/0/Download';

    expect(isSameOrDescendantPath(dir, dir)).toBe(true);
    expect(isStrictDescendantPath(dir, sub)).toBe(true);
    expect(isStrictDescendantPath(sub, dir)).toBe(false);
    expect(parentOfVfsPath(file)).toBe(dir);
    expect(joinVfsChild(dir, 'Work')).toBe(sub);

    expect(
      validateTransferTarget({
        items: [dir],
        mode: 'MOVE',
        target: sub,
        targetNode: { isDirectory: true, canWrite: true },
      }),
    ).toEqual({ allowed: false, reason: 'INSIDE_SOURCE' });

    expect(
      validateTransferTarget({
        items: [file],
        mode: 'MOVE',
        target: dir,
        targetNode: { isDirectory: true, canWrite: true },
      }),
    ).toEqual({ allowed: false, reason: 'SAME_DIRECTORY' });

    expect(
      validateTransferTarget({
        items: [file],
        mode: 'COPY',
        target: other,
        targetNode: { isDirectory: true, canWrite: false },
      }),
    ).toEqual({ allowed: false, reason: 'READ_ONLY_TARGET' });

    expect(
      validateTransferTarget({
        items: [file],
        mode: 'COPY',
        target: other,
        targetNode: { isDirectory: true, canWrite: true },
      }),
    ).toEqual({ allowed: true, reason: 'ALLOWED' });
  });

  it('recognizes zip and rar archive extensions including multi-volume names', () => {
    expect(isArchiveFileName('bundle.zip')).toBe(true);
    expect(isArchiveFileName('x.rar')).toBe(true);
    expect(isArchiveFileName('x.part2.rar')).toBe(true);
    expect(isArchiveFileName('ARCHIVE.RAR')).toBe(true);
    expect(isArchiveFileName('notes.txt')).toBe(false);
  });

  it('builds breadcrumbs anchored to rootBase', () => {
    const crumbs = buildBreadcrumbs(
      'file:///storage/emulated/0/DCIM/Camera',
      'file:///storage/emulated/0',
      'Internal',
    );
    expect(crumbs).toEqual([
      { label: 'Internal', path: 'file:///storage/emulated/0' },
      { label: 'DCIM', path: 'file:///storage/emulated/0/DCIM' },
      { label: 'Camera', path: 'file:///storage/emulated/0/DCIM/Camera' },
    ]);
  });
});

describe('NearbyStatusCopy (NearbyStatusCopyTest.kt port)', () => {
  const cjk = /[\u3000-\u303F\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF\uFF00-\uFFEF]/;

  it('orders permissions -> bluetooth -> location', () => {
    expect(
      nearbyAccessIssue({
        hasBleHardware: false,
        hasAllNearbyPermissions: false,
        bluetoothOn: false,
        needsLocationServices: true,
      }),
    ).toBeNull();
    expect(
      nearbyAccessIssue({
        hasBleHardware: true,
        hasAllNearbyPermissions: false,
        bluetoothOn: false,
        needsLocationServices: true,
      }),
    ).toBe('PERMISSIONS');
    expect(
      nearbyAccessIssue({
        hasBleHardware: true,
        hasAllNearbyPermissions: true,
        bluetoothOn: false,
        needsLocationServices: true,
      }),
    ).toBe('BLUETOOTH_OFF');
    expect(
      nearbyAccessIssue({
        hasBleHardware: true,
        hasAllNearbyPermissions: true,
        bluetoothOn: true,
        needsLocationServices: true,
      }),
    ).toBe('LOCATION_OFF');
    expect(
      nearbyAccessIssue({
        hasBleHardware: true,
        hasAllNearbyPermissions: true,
        bluetoothOn: true,
        needsLocationServices: false,
      }),
    ).toBeNull();
  });

  it('matches hints, actions, headers, and empty states', () => {
    expect(nearbyIssueHint('PERMISSIONS')).toBe(
      'Allow Bluetooth & Nearby Wi-Fi for QR-free nearby transfer',
    );
    expect(nearbyIssueActionLabel('PERMISSIONS')).toBe('Allow');
    expect(nearbyIssueHint('BLUETOOTH_OFF')).toBe(
      'Turn on Bluetooth for QR-free nearby discovery',
    );
    expect(nearbyIssueActionLabel('BLUETOOTH_OFF')).toBe('Turn on');
    expect(nearbyIssueHint('LOCATION_OFF')).toBe(
      'Turn on Location for Bluetooth & hotspot discovery',
    );
    expect(nearbyIssueActionLabel('LOCATION_OFF')).toBe('Settings');

    expect(nearbyHeaderStatus('READY', false, false)).toEqual({
      text: 'Bluetooth ready · No QR',
      bluetooth: true,
    });
    expect(nearbyHeaderStatus('READY', true, false)).toEqual({
      text: 'Bluetooth + Wi-Fi ready',
      bluetooth: true,
    });
    expect(nearbyHeaderStatus('READY', true, true)).toEqual({
      text: 'Read-only on',
      bluetooth: false,
    });

    expect(nearbyHeaderStatus('UNSUPPORTED', false, false)?.text).toBe(
      'Start HTTP Share to be discoverable',
    );
    const otherStates: BleAvailability[] = ['BT_OFF', 'NO_PERMISSION', 'LOCATION_OFF'];
    for (const a of otherStates) {
      expect(nearbyHeaderStatus(a, false, false)).toBeNull();
      expect(nearbyHeaderStatus(a, true, false)?.text).toBe('Wi-Fi ready');
    }

    expect(nearbyEmptyState('READY', false)).toBe(
      'No devices yet — open Files on the other phone to discover via Bluetooth (no QR or shared Wi-Fi needed), or start HTTP Share for LAN.',
    );
    expect(nearbyEmptyState('READY', true)).toContain('Bluetooth');
    expect(nearbyEmptyState('BT_OFF', false)).toContain('enable Bluetooth');
    expect(nearbyEmptyState('UNSUPPORTED', false)).toContain('HTTP Share');
    expect(nearbySearchingLabel('READY', true)).toBe('Scanning local network…');
    expect(nearbySearchingLabel('READY', false)).toContain('Bluetooth');

    expect(transferEmptyState(true)).toBe(
      'Looking for nearby devices over Bluetooth, Wi-Fi and Nearby P2P… Open Files on the other phone — no QR or password needed.',
    );
    expect(transferEmptyState(false).startsWith('Turn on Discoverable above')).toBe(true);
    expect(NEARBY_COPY_EN.FILE_SERVER_TITLE).toBe('HTTP & FTP Server');
  });

  it('keeps all NearbyStatusCopy English-only with zero CJK characters', () => {
    for (const value of Object.values(NEARBY_COPY_EN)) {
      expect(cjk.test(value)).toBe(false);
    }
    expect(NEARBY_COPY_EN.HOTSPOT_DIRECT_LABEL).toBe('Hotspot Direct');
    expect(NEARBY_COPY_EN.SCAN_QR_LABEL).toBe('Scan QR');
  });
});
