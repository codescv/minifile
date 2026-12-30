import { describe, expect, it } from 'vitest';
import type { MainTabId } from '@minifile/platform';
import {
  MAIN_TABS,
  MainTabPagerSync,
  type MainTabPagerCommand,
  type MainTabPagerSyncState,
} from './tab-pager-sync.js';

class Harness {
  activeTab: MainTabId;
  state: MainTabPagerSyncState;
  currentPage: number;
  settledPage: number;
  scrolling = false;
  targetPage: number;
  pagerVisible = true;
  selectTabCalls: MainTabId[] = [];
  commands: MainTabPagerCommand[] = [];
  pagesComposedByProgrammaticScroll: number[] = [];

  constructor(initialTab: MainTabId = 'BROWSE') {
    this.activeTab = initialTab;
    this.state = MainTabPagerSync.initialState(initialTab);
    this.currentPage = MainTabPagerSync.pageOf(initialTab);
    this.settledPage = this.currentPage;
    this.targetPage = this.currentPage;
  }

  vmSetsTab(tab: MainTabId, runEffect = true): void {
    this.activeTab = tab;
    if (runEffect) this.runActiveTabEffect();
  }

  setOverlayVisible(overlayShown: boolean): void {
    this.pagerVisible = !overlayShown;
    this.runActiveTabEffect();
  }

  runActiveTabEffect(completeScroll = true): void {
    const change = MainTabPagerSync.onActiveTabChanged(
      this.state,
      this.activeTab,
      this.currentPage,
      this.scrolling,
      this.pagerVisible,
    );
    this.state = change.state;
    this.commands.push(change.command);
    if (change.command.type === 'ANIMATE_TO') {
      const target = change.command.page;
      const start = Math.min(this.currentPage, target);
      const end = Math.max(this.currentPage, target);
      for (let p = start; p <= end; p++) this.pagesComposedByProgrammaticScroll.push(p);
      if (completeScroll) this.finishProgrammatic(target);
    } else if (change.command.type === 'SNAP_TO') {
      const target = change.command.page;
      this.pagesComposedByProgrammaticScroll.push(target);
      if (completeScroll) this.finishProgrammatic(target);
    }
  }

  private finishProgrammatic(page: number): void {
    this.currentPage = page;
    this.targetPage = page;
    this.scrolling = false;
    this.state = MainTabPagerSync.onProgrammaticScrollFinished(this.state, page);
    this.settle(page);
  }

  settle(page: number): void {
    this.settledPage = page;
    const result = MainTabPagerSync.onPageSettled(this.state, page, this.activeTab);
    this.state = result.state;
    if (result.tabToSelect) {
      this.selectTabCalls.push(result.tabToSelect);
      this.vmSetsTab(result.tabToSelect);
    }
  }

  userDragStart(towardPage: number): void {
    this.scrolling = true;
    this.state = MainTabPagerSync.onUserDragStarted(this.state);
    this.targetPage = towardPage;
  }

  userRelease(landOn: number): void {
    this.currentPage = landOn;
    this.targetPage = landOn;
    this.scrolling = false;
    this.settle(landOn);
  }

  userSwipe(to: number): void {
    this.userDragStart(to);
    this.userRelease(to);
  }

  selected(): MainTabId {
    return MainTabPagerSync.selectedTab(
      this.state,
      this.activeTab,
      this.scrolling,
      this.targetPage,
      this.settledPage,
    );
  }
}

describe('MainTabPagerSync (1:1 port of MainTabPagerSyncTest.kt — 14 tests)', () => {
  it('mapping_pagesFollowMainTabEntriesOrderAndClamp', () => {
    expect(MainTabPagerSync.pageCount).toBe(3);
    expect(MainTabPagerSync.pageOf('BROWSE')).toBe(0);
    expect(MainTabPagerSync.pageOf('TRANSFER')).toBe(1);
    expect(MainTabPagerSync.pageOf('SETTINGS')).toBe(2);
    for (const tab of MAIN_TABS) {
      expect(MainTabPagerSync.tabAt(MainTabPagerSync.pageOf(tab))).toBe(tab);
    }
    expect(MainTabPagerSync.tabAt(-1)).toBe('BROWSE');
    expect(MainTabPagerSync.tabAt(99)).toBe('SETTINGS');
    expect(MainTabPagerSync.initialState('SETTINGS')).toEqual({
      syncedPage: 2,
      programmaticTarget: null,
      lastPagerVisible: true,
    });
  });

  it('userSwipes_commitExactlyOneSelectTabPerSettledGestureWithoutPingPong', () => {
    const h = new Harness();
    h.userSwipe(1);
    expect(h.selectTabCalls).toEqual(['TRANSFER']);
    expect(h.activeTab).toBe('TRANSFER');
    expect(h.commands[h.commands.length - 1]).toEqual({ type: 'NONE' });

    h.userSwipe(2);
    expect(h.selectTabCalls).toEqual(['TRANSFER', 'SETTINGS']);
    h.userSwipe(1);
    h.userSwipe(0);
    expect(h.selectTabCalls).toEqual(['TRANSFER', 'SETTINGS', 'TRANSFER', 'BROWSE']);
    expect(h.commands.every((c) => c.type === 'NONE')).toBe(true);
    expect(h.state.programmaticTarget).toBeNull();
    expect(h.selected()).toBe('BROWSE');
  });

  it('abortedSwipe_returningToSamePage_doesNotCallSelectTab', () => {
    const h = new Harness();
    h.userDragStart(1);
    expect(h.selected()).toBe('TRANSFER');
    h.userRelease(0);
    expect(h.selectTabCalls).toEqual([]);
    expect(h.selected()).toBe('BROWSE');
  });

  it('navigationBarJumpBrowseToSettings_snapsWithoutComposingOrSelectingTransfer', () => {
    const h = new Harness();
    h.vmSetsTab('SETTINGS', false);
    expect(h.selected()).toBe('SETTINGS');
    h.runActiveTabEffect();
    expect(h.commands).toEqual([{ type: 'SNAP_TO', page: 2 }]);
    expect(h.pagesComposedByProgrammaticScroll).toEqual([2]);
    expect(h.selectTabCalls).toEqual([]);
    expect(h.currentPage).toBe(2);
    expect(h.selected()).toBe('SETTINGS');

    h.vmSetsTab('BROWSE');
    expect(h.commands[h.commands.length - 1]).toEqual({ type: 'SNAP_TO', page: 0 });
    expect(h.pagesComposedByProgrammaticScroll).not.toContain(1);
    expect(h.selectTabCalls).toEqual([]);
    expect(h.selected()).toBe('BROWSE');
  });

  it('adjacentProgrammaticTabChange_animates', () => {
    const h = new Harness();
    h.vmSetsTab('TRANSFER');
    expect(h.commands[h.commands.length - 1]).toEqual({ type: 'ANIMATE_TO', page: 1 });
    h.vmSetsTab('SETTINGS');
    expect(h.commands[h.commands.length - 1]).toEqual({ type: 'ANIMATE_TO', page: 2 });
    h.vmSetsTab('TRANSFER');
    h.vmSetsTab('BROWSE');
    expect(h.commands[h.commands.length - 1]).toEqual({ type: 'ANIMATE_TO', page: 0 });
    expect(h.selectTabCalls).toEqual([]);
  });

  it('intermediateSettleDuringProgrammaticJump_isIgnored', () => {
    const h = new Harness();
    h.vmSetsTab('TRANSFER', false);
    h.runActiveTabEffect(false);
    h.scrolling = true;
    h.vmSetsTab('SETTINGS', false);
    expect(h.selected()).toBe('SETTINGS');
    h.runActiveTabEffect(false);
    expect(h.state.programmaticTarget).toBe(2);
    h.scrolling = false;
    h.currentPage = 1;
    h.settle(1);
    expect(h.selectTabCalls).toEqual([]);
    expect(h.activeTab).toBe('SETTINGS');
    expect(h.selected()).toBe('SETTINGS');

    h.currentPage = 2;
    h.state = MainTabPagerSync.onProgrammaticScrollFinished(h.state, 2);
    h.settle(2);
    expect(h.state.programmaticTarget).toBeNull();
    expect(h.selectTabCalls).toEqual([]);
  });

  it('userDragDuringProgrammaticJump_takesOverAndCommitsLandingPage', () => {
    const h = new Harness();
    h.vmSetsTab('TRANSFER', false);
    h.runActiveTabEffect(false);
    expect(h.state.programmaticTarget).toBe(1);
    h.userDragStart(0);
    expect(h.state.programmaticTarget).toBeNull();
    expect(h.selected()).toBe('BROWSE');
    h.userRelease(0);
    expect(h.selectTabCalls).toEqual(['BROWSE']);
    expect(h.activeTab).toBe('BROWSE');
  });

  it('userDragLandingOnProgrammaticTarget_doesNotDuplicateSelectTab', () => {
    const h = new Harness();
    h.vmSetsTab('TRANSFER', false);
    h.runActiveTabEffect(false);
    h.userDragStart(1);
    h.userRelease(1);
    expect(h.selectTabCalls).toEqual([]);
    expect(h.selected()).toBe('TRANSFER');
  });

  it('settledButNotYetCommittedGesture_keepsIndicatorOnNewTab', () => {
    const state = MainTabPagerSync.initialState('BROWSE');
    expect(MainTabPagerSync.selectedTab(state, 'BROWSE', false, 1, 1)).toBe('TRANSFER');
    expect(
      MainTabPagerSync.selectedTab(MainTabPagerSync.initialState('TRANSFER'), 'TRANSFER', true, 2, 1),
    ).toBe('SETTINGS');
  });

  it('tabChangeWhileOverlayShown_snapsHiddenPagerAndOverlayCloseKeepsPage', () => {
    const h = new Harness();
    h.setOverlayVisible(true);
    expect(h.commands[h.commands.length - 1]).toEqual({ type: 'NONE' });
    h.vmSetsTab('TRANSFER');
    expect(h.commands[h.commands.length - 1]).toEqual({ type: 'SNAP_TO', page: 1 });
    h.setOverlayVisible(false);
    expect(h.commands[h.commands.length - 1]).toEqual({ type: 'NONE' });
    expect(h.currentPage).toBe(1);
    expect(h.selected()).toBe('TRANSFER');
    expect(h.selectTabCalls).toEqual([]);
  });

  it('overlayClosedTogetherWithAdjacentTabChange_snapsInsteadOfAnimating', () => {
    const h = new Harness();
    h.setOverlayVisible(true);
    h.pagerVisible = true;
    h.vmSetsTab('TRANSFER');
    expect(h.commands[h.commands.length - 1]).toEqual({ type: 'SNAP_TO', page: 1 });
    h.vmSetsTab('BROWSE');
    expect(h.commands[h.commands.length - 1]).toEqual({ type: 'ANIMATE_TO', page: 0 });
  });

  it('programmaticChangeWhilePagerAlreadyOnTarget_clearsWithoutCommand', () => {
    const state = MainTabPagerSync.initialState('BROWSE');
    const change = MainTabPagerSync.onActiveTabChanged(state, 'TRANSFER', 1, false, true);
    expect(change.command).toEqual({ type: 'NONE' });
    expect(change.state).toEqual({
      syncedPage: 1,
      programmaticTarget: null,
      lastPagerVisible: true,
    });
  });

  it('idlePagerDriftedFromSyncedPage_isSnappedBack', () => {
    const state = MainTabPagerSync.initialState('SETTINGS');
    const change = MainTabPagerSync.onActiveTabChanged(state, 'SETTINGS', 0, false, true);
    expect(change.command).toEqual({ type: 'SNAP_TO', page: 2 });
    expect(change.state.programmaticTarget).toBe(2);

    const dragging = MainTabPagerSync.onActiveTabChanged(state, 'SETTINGS', 1, true, true);
    expect(dragging.command).toEqual({ type: 'NONE' });
  });

  it('restoredTabAfterProcessDeath_startsSyncedOnRestoredPage', () => {
    const h = new Harness('SETTINGS');
    h.runActiveTabEffect();
    expect(h.commands).toEqual([{ type: 'NONE' }]);
    expect(h.selected()).toBe('SETTINGS');
    h.userSwipe(1);
    expect(h.selectTabCalls).toEqual(['TRANSFER']);
  });
});
