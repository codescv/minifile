/**
 * Pure-TS Dual Back-Stack Navigation & Clipboard Store.
 *
 * Ports Android `MainViewModel` back-navigation semantics (`overlayBackStack` +
 * `browserBackStack`), clipboard state (`ClipboardHolder`), process-death restoration
 * (`PersistedNavStateDto`), and `window.__minifileHandleBack()`.
 */

import {
  isArchiveFileName,
  isImageOrVideoNode,
  isKnownTextFileName,
  isPdfFileName,
  isSameOrDescendantPath,
  parentOfVfsPath,
  type FavoriteDto,
  type GalleryScopeDto,
  type MainTabId,
  type PersistedNavStateDto,
  type VfsPathString,
} from '@minifile/platform';

export type OverlayRoute =
  | { readonly kind: 'FAVORITES' }
  | { readonly kind: 'TEXT_EDITOR'; readonly path: VfsPathString }
  | { readonly kind: 'ARCHIVE_PREVIEW'; readonly path: VfsPathString }
  | { readonly kind: 'PDF_VIEWER'; readonly path: VfsPathString }
  | {
      readonly kind: 'MEDIA_VIEWER';
      readonly paths: readonly VfsPathString[];
      readonly initialIndex: number;
      readonly itemKinds?: Readonly<Record<string, 'IMAGE' | 'VIDEO'>>;
      readonly itemNames?: Readonly<Record<string, string>>;
    }
  | {
      readonly kind: 'MEDIA_EDITOR';
      readonly path: VfsPathString;
      readonly mediaKind?: 'IMAGE' | 'VIDEO';
      readonly displayName?: string;
    };

export interface ClipboardState {
  readonly items: readonly VfsPathString[];
  readonly mode: 'COPY' | 'MOVE';
}

export interface BrowserBackEntry {
  readonly tab: MainTabId;
  readonly dir: VfsPathString | null;
  readonly rootVolumeName: string | null;
  readonly rootVolumeBase: VfsPathString | null;
  readonly overlay: OverlayRoute | null;
  readonly galleryLibraryActive: boolean;
}

export interface NavigationState {
  readonly activeTab: MainTabId;
  readonly overlay: OverlayRoute | null;
  readonly overlayBackStack: readonly OverlayRoute[];
  readonly currentDir: VfsPathString | null;
  readonly rootVolumeName: string | null;
  readonly rootVolumeBase: VfsPathString | null;
  readonly lens: 'FILES' | 'GALLERY';
  readonly galleryLibraryActive: boolean;
  readonly galleryScope: GalleryScopeDto | null;
  readonly browserBackStack: readonly BrowserBackEntry[];
  readonly searchActive: boolean;
  readonly searchQuery: string;
  readonly selectedPaths: ReadonlySet<VfsPathString>;
  readonly clipboard: ClipboardState | null;
}

export function createInitialNavigationState(
  restored?: PersistedNavStateDto | null,
): NavigationState {
  const validTab: MainTabId =
    restored?.tab === 'BROWSE' || restored?.tab === 'TRANSFER' || restored?.tab === 'SETTINGS'
      ? restored.tab
      : 'BROWSE';
  let galleryScope: GalleryScopeDto | null = null;
  if (restored?.galleryScopeJson) {
    try {
      galleryScope = JSON.parse(restored.galleryScopeJson) as GalleryScopeDto;
    } catch {
      galleryScope = null;
    }
  }
  return {
    activeTab: validTab,
    overlay: null,
    overlayBackStack: [],
    currentDir: restored?.dir ?? null,
    rootVolumeName: restored?.rootVolumeName ?? null,
    rootVolumeBase: restored?.rootVolumeBase ?? null,
    lens: restored?.lens === 'GALLERY' ? 'GALLERY' : 'FILES',
    galleryLibraryActive: galleryScope?.kind === 'LIBRARY',
    galleryScope,
    browserBackStack: [],
    searchActive: false,
    searchQuery: '',
    selectedPaths: new Set(),
    clipboard: null,
  };
}

export function toPersistedNavState(state: NavigationState): PersistedNavStateDto {
  return {
    tab: state.activeTab,
    dir: state.currentDir,
    rootVolumeName: state.rootVolumeName,
    rootVolumeBase: state.rootVolumeBase,
    lens: state.lens,
    galleryScopeJson: state.galleryScope ? JSON.stringify(state.galleryScope) : null,
  };
}

export function setClipboard(
  state: NavigationState,
  items: readonly VfsPathString[],
  mode: 'COPY' | 'MOVE',
): NavigationState {
  const unique = Array.from(new Set(items));
  if (unique.length === 0) {
    return { ...state, clipboard: null };
  }
  return {
    ...state,
    clipboard: { items: unique, mode },
    selectedPaths: new Set(),
  };
}

export function clearClipboard(state: NavigationState): NavigationState {
  return { ...state, clipboard: null };
}

export function selectTab(state: NavigationState, tab: MainTabId): NavigationState {
  if (state.activeTab === tab) return state;
  return { ...state, activeTab: tab };
}

export function openOverlay(state: NavigationState, next: OverlayRoute): NavigationState {
  const nextStack = state.overlay ? [...state.overlayBackStack, state.overlay] : state.overlayBackStack;
  return {
    ...state,
    overlay: next,
    overlayBackStack: nextStack,
  };
}

export function closeOverlay(state: NavigationState): NavigationState {
  if (!state.overlay) return state;
  if (state.overlayBackStack.length > 0) {
    const prev = state.overlayBackStack[state.overlayBackStack.length - 1]!;
    return {
      ...state,
      overlay: prev,
      overlayBackStack: state.overlayBackStack.slice(0, -1),
    };
  }
  return {
    ...state,
    overlay: null,
  };
}

export function openVolumeRoot(
  state: NavigationState,
  rootPath: VfsPathString,
  volumeName: string,
): NavigationState {
  const entry: BrowserBackEntry = {
    tab: state.activeTab,
    dir: state.currentDir,
    rootVolumeName: state.rootVolumeName,
    rootVolumeBase: state.rootVolumeBase,
    overlay: state.overlay,
    galleryLibraryActive: state.galleryLibraryActive,
  };
  return {
    ...state,
    activeTab: 'BROWSE',
    overlay: null,
    overlayBackStack: [],
    currentDir: rootPath,
    rootVolumeName: volumeName,
    rootVolumeBase: rootPath,
    lens: 'FILES',
    galleryLibraryActive: false,
    galleryScope: null,
    browserBackStack: [...state.browserBackStack, entry],
    searchActive: false,
    searchQuery: '',
    selectedPaths: new Set(),
  };
}

export function openGalleryLibrary(
  state: NavigationState,
  scope: GalleryScopeDto = { kind: 'LIBRARY' },
): NavigationState {
  const entry: BrowserBackEntry = {
    tab: state.activeTab,
    dir: state.currentDir,
    rootVolumeName: state.rootVolumeName,
    rootVolumeBase: state.rootVolumeBase,
    overlay: state.overlay,
    galleryLibraryActive: state.galleryLibraryActive,
  };
  return {
    ...state,
    activeTab: 'BROWSE',
    overlay: null,
    galleryLibraryActive: true,
    galleryScope: scope,
    lens: 'GALLERY',
    browserBackStack: [...state.browserBackStack, entry],
    selectedPaths: new Set(),
  };
}

export function navigateToDirectory(
  state: NavigationState,
  dir: VfsPathString,
  opts?: { rootVolumeName?: string; rootVolumeBase?: VfsPathString; lens?: 'FILES' | 'GALLERY' },
): NavigationState {
  if (state.currentDir === dir && !state.galleryLibraryActive) {
    return state;
  }

  // Ancestor breadcrumb jump: truncate browserBackStack if dir already appears in history
  const existingIdx = state.browserBackStack.findIndex(
    (e) => e.dir === dir && e.overlay === null && !e.galleryLibraryActive,
  );
  if (existingIdx >= 0) {
    const kept = state.browserBackStack.slice(0, existingIdx);
    const targetEntry = state.browserBackStack[existingIdx]!;
    return {
      ...state,
      activeTab: 'BROWSE',
      overlay: null,
      currentDir: dir,
      rootVolumeName: opts?.rootVolumeName ?? targetEntry.rootVolumeName,
      rootVolumeBase: opts?.rootVolumeBase ?? targetEntry.rootVolumeBase,
      lens: opts?.lens ?? 'FILES',
      galleryLibraryActive: false,
      galleryScope: null,
      browserBackStack: kept,
      searchActive: false,
      searchQuery: '',
      selectedPaths: new Set(),
    };
  }

  const prevEntry: BrowserBackEntry = {
    tab: state.activeTab,
    dir: state.currentDir,
    rootVolumeName: state.rootVolumeName,
    rootVolumeBase: state.rootVolumeBase,
    overlay: state.overlay,
    galleryLibraryActive: state.galleryLibraryActive,
  };

  return {
    ...state,
    activeTab: 'BROWSE',
    overlay: null,
    currentDir: dir,
    rootVolumeName: opts?.rootVolumeName ?? state.rootVolumeName,
    rootVolumeBase: opts?.rootVolumeBase ?? state.rootVolumeBase,
    lens: opts?.lens ?? 'FILES',
    galleryLibraryActive: false,
    galleryScope: null,
    browserBackStack: [...state.browserBackStack, prevEntry],
    searchActive: false,
    searchQuery: '',
    selectedPaths: new Set(),
  };
}

export function overlayForFilePath(path: VfsPathString, mimeType = ''): OverlayRoute | null {
  const name = path.split('/').pop() ?? path;
  if (isPdfFileName(name) || mimeType === 'application/pdf') {
    return { kind: 'PDF_VIEWER', path };
  }
  if (isArchiveFileName(name)) {
    return { kind: 'ARCHIVE_PREVIEW', path };
  }
  if (isImageOrVideoNode({ isDirectory: false, mimeType, name })) {
    return { kind: 'MEDIA_VIEWER', paths: [path], initialIndex: 0 };
  }
  if (isKnownTextFileName(name) || mimeType.startsWith('text/') || mimeType === 'application/json') {
    return { kind: 'TEXT_EDITOR', path };
  }
  return null;
}

export function openFavorite(
  state: NavigationState,
  fav: Pick<FavoriteDto, 'path' | 'name' | 'isDirectory'>,
): NavigationState {
  if (!fav.isDirectory) {
    const fileOverlay = overlayForFilePath(fav.path);
    if (fileOverlay) {
      return openOverlay(state, fileOverlay);
    }
    return state;
  }

  const prevEntry: BrowserBackEntry = {
    tab: state.activeTab,
    dir: state.currentDir,
    rootVolumeName: state.rootVolumeName,
    rootVolumeBase: state.rootVolumeBase,
    overlay: state.overlay,
    galleryLibraryActive: state.galleryLibraryActive,
  };

  return {
    ...state,
    activeTab: 'BROWSE',
    overlay: null,
    overlayBackStack: [],
    currentDir: fav.path,
    rootVolumeName: state.rootVolumeName ?? fav.name,
    rootVolumeBase: state.rootVolumeBase,
    lens: 'FILES',
    galleryLibraryActive: false,
    galleryScope: null,
    browserBackStack: [...state.browserBackStack, prevEntry],
    searchActive: false,
    searchQuery: '',
    selectedPaths: new Set(),
  };
}

export function toggleSelection(state: NavigationState, path: VfsPathString): NavigationState {
  const next = new Set(state.selectedPaths);
  if (next.has(path)) next.delete(path);
  else next.add(path);
  return { ...state, selectedPaths: next };
}

export function setSelection(state: NavigationState, paths: Iterable<VfsPathString>): NavigationState {
  return { ...state, selectedPaths: new Set(paths) };
}

export function clearSelection(state: NavigationState): NavigationState {
  if (state.selectedPaths.size === 0) return state;
  return { ...state, selectedPaths: new Set() };
}

export function setSearchState(
  state: NavigationState,
  searchActive: boolean,
  searchQuery = state.searchQuery,
): NavigationState {
  return {
    ...state,
    searchActive,
    searchQuery: searchActive ? searchQuery : '',
  };
}

export function navigateUpOrHome(state: NavigationState): NavigationState {
  if (state.browserBackStack.length > 0) {
    const prev = state.browserBackStack[state.browserBackStack.length - 1]!;
    return {
      ...state,
      activeTab: prev.tab,
      currentDir: prev.dir,
      rootVolumeName: prev.rootVolumeName,
      rootVolumeBase: prev.rootVolumeBase,
      overlay: prev.overlay,
      overlayBackStack: [],
      galleryLibraryActive: prev.galleryLibraryActive,
      galleryScope: prev.galleryLibraryActive ? { kind: 'LIBRARY' } : null,
      lens: prev.galleryLibraryActive ? 'GALLERY' : 'FILES',
      browserBackStack: state.browserBackStack.slice(0, -1),
      searchActive: false,
      searchQuery: '',
      selectedPaths: new Set(),
    };
  }

  if (state.galleryLibraryActive) {
    return {
      ...state,
      galleryLibraryActive: false,
      galleryScope: null,
      lens: 'FILES',
      selectedPaths: new Set(),
    };
  }

  if (!state.currentDir) {
    return state;
  }

  // Cold process-death restore fallback: walk up parent until rootVolumeBase, then Storage Home
  if (state.rootVolumeBase && state.currentDir === state.rootVolumeBase) {
    return {
      ...state,
      currentDir: null,
      rootVolumeName: null,
      rootVolumeBase: null,
      lens: 'FILES',
      searchActive: false,
      searchQuery: '',
      selectedPaths: new Set(),
    };
  }

  const parent = parentOfVfsPath(state.currentDir);
  if (
    parent &&
    parent !== state.currentDir &&
    (!state.rootVolumeBase || isSameOrDescendantPath(state.rootVolumeBase, parent))
  ) {
    return {
      ...state,
      currentDir: parent,
      lens: 'FILES',
      searchActive: false,
      searchQuery: '',
      selectedPaths: new Set(),
    };
  }

  return {
    ...state,
    currentDir: null,
    rootVolumeName: null,
    rootVolumeBase: null,
    lens: 'FILES',
    searchActive: false,
    searchQuery: '',
    selectedPaths: new Set(),
  };
}

export function canHandleBack(state: NavigationState, hasOpenModal = false): boolean {
  if (hasOpenModal) return true;
  if (state.overlay !== null) return true;
  if (state.activeTab !== 'BROWSE') return true;
  if (state.selectedPaths.size > 0) return true;
  if (state.searchActive) return true;
  if (state.galleryLibraryActive) return true;
  if (state.currentDir !== null) return true;
  return false;
}

export interface HandleBackResult {
  readonly handled: boolean;
  readonly state: NavigationState;
}

/**
 * Deterministic back priority matching Android `MainViewModel.handleBack()`:
 * 1. Open overlay (`overlayBackStack`)
 * 2. Non-Browse tab -> returns to `BROWSE` without mutating browse state
 * 3. Active multi-selection -> clears selection
 * 4. Active search -> closes search
 * 5. Gallery library / current directory -> pops `browserBackStack` or walks up to Storage Home
 * 6. Storage Home -> returns `handled: false` (caller minimizes app)
 */
export function handleBackNavigation(state: NavigationState): HandleBackResult {
  if (state.overlay !== null) {
    return { handled: true, state: closeOverlay(state) };
  }
  if (state.activeTab !== 'BROWSE') {
    return { handled: true, state: { ...state, activeTab: 'BROWSE' } };
  }
  if (state.selectedPaths.size > 0) {
    return { handled: true, state: clearSelection(state) };
  }
  if (state.searchActive) {
    return { handled: true, state: setSearchState(state, false) };
  }
  if (state.galleryLibraryActive || state.currentDir !== null) {
    return { handled: true, state: navigateUpOrHome(state) };
  }
  return { handled: false, state };
}
