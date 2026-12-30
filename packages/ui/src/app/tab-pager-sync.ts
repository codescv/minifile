/**
 * Pure-TS 1:1 port of Android `MainTabPagerSync.kt`.
 *
 * Arbitrates two-way sync between the 3-tab horizontal swipe pager and the active tab
 * (`BROWSE` = 0, `TRANSFER` = 1, `SETTINGS` = 2) with zero ping-pong loops and instant
 * snapping on `0 <-> 2` jumps so `Transfer` never transiently mounts and starts peer discovery.
 */

import type { MainTabId } from '@minifile/platform';

export const MAIN_TABS: readonly MainTabId[] = ['BROWSE', 'TRANSFER', 'SETTINGS'] as const;

export const MAIN_TAB_DEFAULT_LABELS: Record<MainTabId, string> = {
  BROWSE: 'Browse',
  TRANSFER: 'Transfer',
  SETTINGS: 'Settings',
};

export interface MainTabPagerSyncState {
  readonly syncedPage: number;
  readonly programmaticTarget: number | null;
  readonly lastPagerVisible: boolean;
}

export type MainTabPagerCommand =
  | { readonly type: 'NONE' }
  | { readonly type: 'ANIMATE_TO'; readonly page: number }
  | { readonly type: 'SNAP_TO'; readonly page: number };

export interface MainTabActiveTabChange {
  readonly state: MainTabPagerSyncState;
  readonly command: MainTabPagerCommand;
}

export interface MainTabPageSettle {
  readonly state: MainTabPagerSyncState;
  readonly tabToSelect: MainTabId | null;
}

export const MainTabPagerSync = {
  get pageCount(): number {
    return MAIN_TABS.length;
  },

  pageOf(tab: MainTabId): number {
    return MAIN_TABS.indexOf(tab);
  },

  tabAt(page: number): MainTabId {
    const clamped = Math.max(0, Math.min(MAIN_TABS.length - 1, Math.trunc(page)));
    return MAIN_TABS[clamped]!;
  },

  initialState(tab: MainTabId): MainTabPagerSyncState {
    return {
      syncedPage: MAIN_TABS.indexOf(tab),
      programmaticTarget: null,
      lastPagerVisible: true,
    };
  },

  onActiveTabChanged(
    state: MainTabPagerSyncState,
    activeTab: MainTabId,
    pagerCurrentPage: number,
    pagerScrolling: boolean,
    pagerVisible: boolean,
  ): MainTabActiveTabChange {
    const target = MAIN_TABS.indexOf(activeTab);
    const canAnimate = pagerVisible && state.lastPagerVisible;

    if (target === state.syncedPage && state.programmaticTarget === null) {
      const drifted = !pagerScrolling && pagerCurrentPage !== target;
      return {
        state: {
          ...state,
          programmaticTarget: drifted ? target : null,
          lastPagerVisible: pagerVisible,
        },
        command: drifted ? { type: 'SNAP_TO', page: target } : { type: 'NONE' },
      };
    }

    if (!pagerScrolling && pagerCurrentPage === target) {
      return {
        state: {
          syncedPage: target,
          programmaticTarget: null,
          lastPagerVisible: pagerVisible,
        },
        command: { type: 'NONE' },
      };
    }

    const command: MainTabPagerCommand =
      canAnimate && Math.abs(pagerCurrentPage - target) <= 1
        ? { type: 'ANIMATE_TO', page: target }
        : { type: 'SNAP_TO', page: target };

    return {
      state: {
        syncedPage: target,
        programmaticTarget: target,
        lastPagerVisible: pagerVisible,
      },
      command,
    };
  },

  onProgrammaticScrollFinished(
    state: MainTabPagerSyncState,
    page: number,
  ): MainTabPagerSyncState {
    if (state.programmaticTarget === page) {
      return { ...state, programmaticTarget: null };
    }
    return state;
  },

  onUserDragStarted(state: MainTabPagerSyncState): MainTabPagerSyncState {
    if (state.programmaticTarget === null) return state;
    return { ...state, programmaticTarget: null };
  },

  onPageSettled(
    state: MainTabPagerSyncState,
    settledPage: number,
    activeTab: MainTabId,
  ): MainTabPageSettle {
    const pending = state.programmaticTarget;
    if (pending !== null) {
      const next = settledPage === pending ? { ...state, programmaticTarget: null } : state;
      return { state: next, tabToSelect: null };
    }
    if (settledPage === state.syncedPage) {
      return { state, tabToSelect: null };
    }
    const tab = MainTabPagerSync.tabAt(settledPage);
    return {
      state: { ...state, syncedPage: MainTabPagerSync.pageOf(tab) },
      tabToSelect: tab !== activeTab ? tab : null,
    };
  },

  selectedTab(
    state: MainTabPagerSyncState,
    activeTab: MainTabId,
    pagerScrolling: boolean,
    pagerTargetPage: number,
    pagerSettledPage: number,
  ): MainTabId {
    if (MainTabPagerSync.pageOf(activeTab) !== state.syncedPage || state.programmaticTarget !== null) {
      return activeTab;
    }
    if (pagerScrolling) {
      return MainTabPagerSync.tabAt(pagerTargetPage);
    }
    return MainTabPagerSync.tabAt(pagerSettledPage);
  },
};
