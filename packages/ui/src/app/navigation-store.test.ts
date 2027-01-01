import { describe, expect, it } from 'vitest';
import {
  canHandleBack,
  clearClipboard,
  createInitialNavigationState,
  handleBackNavigation,
  navigateToDirectory,
  navigateUpOrHome,
  openFavorite,
  openOverlay,
  openVolumeRoot,
  selectTab,
  setClipboard,
  setSearchState,
  toPersistedNavState,
  toggleSelection,
  type NavigationState,
} from './navigation-store.js';
import {
  MAIN_TABS,
  MAIN_TAB_DEFAULT_LABELS,
  MainTabPagerSync,
  type MainTabPagerSyncState,
} from './tab-pager-sync.js';

const ROOT = 'file:///storage/emulated/0';

function swipeTo(
  nav: NavigationState,
  sync: MainTabPagerSyncState,
  page: number,
): { nav: NavigationState; sync: MainTabPagerSyncState } {
  const settle = MainTabPagerSync.onPageSettled(sync, page, nav.activeTab);
  const nextNav = settle.tabToSelect ? selectTab(nav, settle.tabToSelect) : nav;
  return { nav: nextNav, sync: settle.state };
}

describe('navigation-store (port of MainViewModelBackNavigationTest & UiModelsTest)', () => {
  it('openFavoriteFolderFromStorageHome_backReturnsDirectlyToStorageHome', () => {
    let nav = createInitialNavigationState();
    const fav = { name: 'TargetFolder', path: `${ROOT}/Work/Projects/2026/TargetFolder`, isDirectory: true };

    nav = openFavorite(nav, fav);
    expect(nav.currentDir).toBe(fav.path);
    expect(nav.overlay).toBeNull();
    expect(canHandleBack(nav)).toBe(true);

    nav = handleBackNavigation(nav).state;
    expect(nav.currentDir).toBeNull();
    expect(nav.overlay).toBeNull();
    expect(canHandleBack(nav)).toBe(false);

    nav = openFavorite(nav, fav);
    nav = navigateUpOrHome(nav);
    expect(nav.currentDir).toBeNull();
    expect(nav.overlay).toBeNull();
  });

  it('openFavoriteFolderThenSubfolder_twoBacksReturnToFavoriteFolderThenStorageHome', () => {
    let nav = createInitialNavigationState();
    const favDir = `${ROOT}/Documents/Clients/Acme`;
    const subDir = `${favDir}/Invoices`;

    nav = openFavorite(nav, { name: 'Acme', path: favDir, isDirectory: true });
    nav = navigateToDirectory(nav, subDir);
    expect(nav.currentDir).toBe(subDir);

    nav = handleBackNavigation(nav).state;
    expect(nav.currentDir).toBe(favDir);
    nav = handleBackNavigation(nav).state;
    expect(nav.currentDir).toBeNull();
  });

  it('openSeeAllFavoritesThenFavoriteFolder_backReturnsToSeeAllFavoritesThenStorageHome', () => {
    let nav = createInitialNavigationState();
    const favDir = `${ROOT}/Media/Photos/Trips/Japan`;
    const day1 = `${favDir}/Day1`;

    nav = openOverlay(nav, { kind: 'FAVORITES' });
    expect(nav.overlay).toEqual({ kind: 'FAVORITES' });

    nav = openFavorite(nav, { name: 'Japan Trip', path: favDir, isDirectory: true });
    expect(nav.currentDir).toBe(favDir);
    expect(nav.overlay).toBeNull();

    nav = navigateToDirectory(nav, day1);
    nav = handleBackNavigation(nav).state;
    expect(nav.currentDir).toBe(favDir);
    nav = handleBackNavigation(nav).state;
    expect(nav.currentDir).toBeNull();
    expect(nav.overlay).toEqual({ kind: 'FAVORITES' });
    nav = handleBackNavigation(nav).state;
    expect(nav.currentDir).toBeNull();
    expect(nav.overlay).toBeNull();
  });

  it('openFavoriteFileFromStorageHome_opensOverlayWithoutChangingCurrentDirAndBackReturnsHome', () => {
    const cases = [
      { path: `${ROOT}/Books/paper.pdf`, expected: { kind: 'PDF_VIEWER', path: `${ROOT}/Books/paper.pdf` } },
      { path: `${ROOT}/Notes/todo.txt`, expected: { kind: 'TEXT_EDITOR', path: `${ROOT}/Notes/todo.txt` } },
      { path: `${ROOT}/Backups/archive.zip`, expected: { kind: 'ARCHIVE_PREVIEW', path: `${ROOT}/Backups/archive.zip` } },
      { path: `${ROOT}/Backups/archive.rar`, expected: { kind: 'ARCHIVE_PREVIEW', path: `${ROOT}/Backups/archive.rar` } },
      { path: `${ROOT}/Backups/archive.part2.rar`, expected: { kind: 'ARCHIVE_PREVIEW', path: `${ROOT}/Backups/archive.part2.rar` } },
    ] as const;

    for (const c of cases) {
      let nav = createInitialNavigationState();
      nav = openFavorite(nav, { name: 'Fav', path: c.path, isDirectory: false });
      expect(nav.currentDir).toBeNull();
      expect(nav.overlay).toEqual(c.expected);
      nav = handleBackNavigation(nav).state;
      expect(nav.currentDir).toBeNull();
      expect(nav.overlay).toBeNull();
    }
  });

  it('openSeeAllFavoritesThenFavoriteFile_backReturnsToSeeAllFavoritesThenStorageHome', () => {
    const files = [
      { path: `${ROOT}/Docs/manual.pdf`, kind: 'PDF_VIEWER' },
      { path: `${ROOT}/Releases/bundle.zip`, kind: 'ARCHIVE_PREVIEW' },
      { path: `${ROOT}/Logs/readme.md`, kind: 'TEXT_EDITOR' },
    ] as const;

    for (const f of files) {
      let nav = createInitialNavigationState();
      nav = openOverlay(nav, { kind: 'FAVORITES' });
      nav = openFavorite(nav, { name: 'Item', path: f.path, isDirectory: false });
      expect(nav.currentDir).toBeNull();
      expect(nav.overlay?.kind).toBe(f.kind);

      nav = handleBackNavigation(nav).state;
      expect(nav.overlay).toEqual({ kind: 'FAVORITES' });
      nav = handleBackNavigation(nav).state;
      expect(nav.overlay).toBeNull();
    }
  });

  it('breadcrumbAncestorTruncationAndColdProcessRestoreFallbackWorkCleanly', () => {
    const folderA = `${ROOT}/FolderA`;
    const folderB = `${folderA}/FolderB`;

    let nav = createInitialNavigationState();
    nav = openVolumeRoot(nav, ROOT, 'Internal');
    nav = navigateToDirectory(nav, folderA);
    nav = navigateToDirectory(nav, folderB);
    expect(nav.currentDir).toBe(folderB);

    // Jump back to root breadcrumb truncates stack so one Back goes directly to Storage Home
    nav = navigateToDirectory(nav, ROOT);
    expect(nav.currentDir).toBe(ROOT);
    nav = handleBackNavigation(nav).state;
    expect(nav.currentDir).toBeNull();

    // Cold restore into deep folder walks up parents cleanly
    let restored = createInitialNavigationState({
      tab: 'BROWSE',
      dir: folderB,
      rootVolumeName: 'Internal',
      rootVolumeBase: ROOT,
      lens: 'FILES',
    });
    expect(restored.currentDir).toBe(folderB);
    restored = handleBackNavigation(restored).state;
    expect(restored.currentDir).toBe(folderA);
    restored = handleBackNavigation(restored).state;
    expect(restored.currentDir).toBe(ROOT);
    restored = handleBackNavigation(restored).state;
    expect(restored.currentDir).toBeNull();
  });

  it('swipeFromBrowseSubfolderWithSearchAndSelection_backReturnsToBrowsePreservingEverything', () => {
    const folder = `${ROOT}/Pictures/Camera`;
    const photo = `${folder}/IMG_0001.jpg`;

    let nav = createInitialNavigationState();
    nav = openVolumeRoot(nav, ROOT, 'Internal');
    nav = navigateToDirectory(nav, folder);
    nav = setSearchState(nav, true, 'IMG');
    nav = toggleSelection(nav, photo);

    for (const targetPage of [1, 2]) {
      let sync = MainTabPagerSync.initialState(nav.activeTab);
      ({ nav, sync } = swipeTo(nav, sync, 1));
      if (targetPage === 2) ({ nav, sync } = swipeTo(nav, sync, 2));
      expect(nav.activeTab).toBe(MainTabPagerSync.tabAt(targetPage));
      expect(nav.currentDir).toBe(folder);
      expect(nav.searchActive).toBe(true);
      expect(nav.searchQuery).toBe('IMG');
      expect(nav.selectedPaths.has(photo)).toBe(true);

      nav = handleBackNavigation(nav).state;
      expect(nav.activeTab).toBe('BROWSE');
      expect(nav.currentDir).toBe(folder);
      expect(nav.searchActive).toBe(true);
      expect(nav.selectedPaths.has(photo)).toBe(true);
    }

    // Regular Browse back chain: selection -> search -> folder -> root -> home
    nav = handleBackNavigation(nav).state;
    expect(nav.selectedPaths.size).toBe(0);
    expect(nav.searchActive).toBe(true);
    nav = handleBackNavigation(nav).state;
    expect(nav.searchActive).toBe(false);
    nav = handleBackNavigation(nav).state;
    expect(nav.currentDir).toBe(ROOT);
    nav = handleBackNavigation(nav).state;
    expect(nav.currentDir).toBeNull();
    expect(canHandleBack(nav)).toBe(false);
  });

  it('swipeBackToBrowse_keepsSelectionAndFolderWithoutAnyBackPress', () => {
    const folder = `${ROOT}/Download`;
    const file = `${folder}/a.txt`;
    let nav = createInitialNavigationState();
    nav = navigateToDirectory(nav, folder);
    nav = toggleSelection(nav, file);

    let sync = MainTabPagerSync.initialState(nav.activeTab);
    ({ nav, sync } = swipeTo(nav, sync, 1));
    expect(nav.activeTab).toBe('TRANSFER');
    ({ nav, sync } = swipeTo(nav, sync, 0));
    expect(nav.activeTab).toBe('BROWSE');
    expect(nav.currentDir).toBe(folder);
    expect(nav.selectedPaths.has(file)).toBe(true);
  });

  it('swipeToSettingsFromStorageHome_backReturnsToBrowseAndSnapsDirectly', () => {
    let nav = createInitialNavigationState();
    expect(canHandleBack(nav)).toBe(false);
    let sync = MainTabPagerSync.initialState(nav.activeTab);
    ({ nav, sync } = swipeTo(nav, sync, 1));
    ({ nav, sync } = swipeTo(nav, sync, 2));
    expect(nav.activeTab).toBe('SETTINGS');
    expect(canHandleBack(nav)).toBe(true);

    nav = handleBackNavigation(nav).state;
    expect(nav.activeTab).toBe('BROWSE');
    const change = MainTabPagerSync.onActiveTabChanged(sync, nav.activeTab, 2, false, true);
    expect(change.command).toEqual({ type: 'SNAP_TO', page: 0 });
    expect(canHandleBack(nav)).toBe(false);
  });

  it('swipedTabIsPersistedAndRestoredCleanly', () => {
    let nav = createInitialNavigationState();
    let sync = MainTabPagerSync.initialState(nav.activeTab);
    ({ nav, sync } = swipeTo(nav, sync, 1));
    expect(toPersistedNavState(nav).tab).toBe('TRANSFER');
    ({ nav, sync } = swipeTo(nav, sync, 2));
    const persisted = toPersistedNavState(nav);
    expect(persisted.tab).toBe('SETTINGS');

    const restored = createInitialNavigationState(persisted);
    expect(restored.activeTab).toBe('SETTINGS');
    expect(MainTabPagerSync.initialState(restored.activeTab).syncedPage).toBe(2);

    const garbage = createInitialNavigationState({ tab: 'NOPE' as 'BROWSE' });
    expect(garbage.activeTab).toBe('BROWSE');
  });

  it('overlayOpenedFromSwipedTab_closesBackToSameTabAndBrowserState', () => {
    const folder = `${ROOT}/Docs`;
    const txt = `${folder}/notes.txt`;
    let nav = navigateToDirectory(createInitialNavigationState(), folder);
    let sync = MainTabPagerSync.initialState(nav.activeTab);
    ({ nav, sync } = swipeTo(nav, sync, 1));
    expect(nav.activeTab).toBe('TRANSFER');

    nav = openOverlay(nav, { kind: 'TEXT_EDITOR', path: txt });
    const hidden = MainTabPagerSync.onActiveTabChanged(sync, nav.activeTab, 1, false, false);
    expect(hidden.command).toEqual({ type: 'NONE' });
    sync = hidden.state;

    nav = handleBackNavigation(nav).state;
    expect(nav.overlay).toBeNull();
    expect(nav.activeTab).toBe('TRANSFER');
    expect(nav.currentDir).toBe(folder);

    nav = handleBackNavigation(nav).state;
    expect(nav.activeTab).toBe('BROWSE');
    expect(nav.currentDir).toBe(folder);
  });

  it('crossTabFavoriteBackNavigation_restoresOriginTabAndDrivesPager', () => {
    const favDir = `${ROOT}/Shared/Inbox`;
    let nav = createInitialNavigationState();
    let sync = MainTabPagerSync.initialState(nav.activeTab);
    ({ nav, sync } = swipeTo(nav, sync, 1));
    ({ nav, sync } = swipeTo(nav, sync, 2));
    expect(nav.activeTab).toBe('SETTINGS');

    nav = openFavorite(nav, { name: 'Inbox', path: favDir, isDirectory: true });
    expect(nav.activeTab).toBe('BROWSE');
    let change = MainTabPagerSync.onActiveTabChanged(sync, nav.activeTab, 2, false, true);
    expect(change.command).toEqual({ type: 'SNAP_TO', page: 0 });
    sync = MainTabPagerSync.onProgrammaticScrollFinished(change.state, 0);

    nav = handleBackNavigation(nav).state;
    expect(nav.activeTab).toBe('SETTINGS');
    change = MainTabPagerSync.onActiveTabChanged(sync, nav.activeTab, 0, false, true);
    expect(change.command).toEqual({ type: 'SNAP_TO', page: 2 });
    expect(MainTabPagerSync.onPageSettled(change.state, 1, nav.activeTab).tabToSelect).toBeNull();
  });

  it('clipboardDeduplicatesAndClearsAndTabLabelsMatchSpec (UiModelsTest port)', () => {
    let nav = createInitialNavigationState();
    expect(nav.clipboard).toBeNull();

    const p1 = `${ROOT}/a.txt`;
    const p2 = `${ROOT}/b.txt`;
    nav = setClipboard(nav, [p1, p2, p1], 'MOVE');
    expect(nav.clipboard).toEqual({ items: [p1, p2], mode: 'MOVE' });

    nav = clearClipboard(nav);
    expect(nav.clipboard).toBeNull();

    expect(MAIN_TABS.map((t) => MAIN_TAB_DEFAULT_LABELS[t])).toEqual([
      'Browse',
      'Transfer',
      'Settings',
    ]);
  });
});
