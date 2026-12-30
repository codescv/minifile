import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createMockPlatform } from '@minifile/platform';
import { AppProvider, useApp } from '../app/AppContext.js';
import { computeMenuPosition, OverflowMenu, type DropdownMenuItemDef } from './Primitives.js';

afterEach(() => {
  cleanup();
});

describe('computeMenuPosition', () => {
  it('places menu below anchor and right-aligned when space below fits', () => {
    const pos = computeMenuPosition({
      anchor: { top: 100, right: 374, bottom: 144, left: 330, width: 44, height: 44 },
      menuWidth: 210,
      menuHeight: 160,
      viewportWidth: 390,
      viewportHeight: 844,
    });
    expect(pos.placement).toBe('below');
    expect(pos.top).toBe(148);
    expect(pos.left).toBe(164);
    expect(pos.top + pos.maxHeight).toBeLessThanOrEqual(844 - 8);
  });

  it('flips menu above anchor when near bottom of viewport (e.g. Recent Favorites row)', () => {
    const pos = computeMenuPosition({
      anchor: { top: 640, right: 374, bottom: 684, left: 330, width: 44, height: 44 },
      menuWidth: 210,
      menuHeight: 220,
      viewportWidth: 390,
      viewportHeight: 844,
      insets: { top: 44, right: 0, bottom: 34, left: 0 },
    });
    expect(pos.placement).toBe('above');
    expect(pos.top).toBe(640 - 4 - 220);
    expect(pos.top).toBeGreaterThanOrEqual(44);
    expect(pos.top + 220).toBeLessThanOrEqual(640 - 4);
    expect(pos.left).toBe(164);
  });

  it('flips menu above anchor for SelectionBottomBar pinned to viewport bottom', () => {
    const pos = computeMenuPosition({
      anchor: { top: 786, right: 382, bottom: 830, left: 338, width: 44, height: 44 },
      menuWidth: 210,
      menuHeight: 180,
      viewportWidth: 390,
      viewportHeight: 844,
      insets: { top: 32, right: 0, bottom: 24, left: 0 },
    });
    expect(pos.placement).toBe('above');
    expect(pos.top).toBe(786 - 4 - 180);
    expect(pos.top + 180).toBeLessThanOrEqual(786 - 4);
    expect(pos.left + 210).toBeLessThanOrEqual(390 - 8);
  });

  it('clamps horizontally inside safe viewport margins on left and right edges', () => {
    const leftEdge = computeMenuPosition({
      anchor: { top: 100, right: 50, bottom: 144, left: 6, width: 44, height: 44 },
      menuWidth: 210,
      menuHeight: 120,
      viewportWidth: 390,
      viewportHeight: 844,
      insets: { left: 16, right: 16 },
    });
    expect(leftEdge.left).toBe(16);

    const rightEdge = computeMenuPosition({
      anchor: { top: 100, right: 410, bottom: 144, left: 366, width: 44, height: 44 },
      menuWidth: 210,
      menuHeight: 120,
      viewportWidth: 390,
      viewportHeight: 844,
      insets: { left: 16, right: 16 },
    });
    expect(rightEdge.left).toBe(390 - 16 - 210);
  });

  it('clamps cleanly inside short landscape viewport when neither side fits full height', () => {
    const pos = computeMenuPosition({
      anchor: { top: 180, right: 820, bottom: 224, left: 776, width: 44, height: 44 },
      menuWidth: 220,
      menuHeight: 320,
      viewportWidth: 844,
      viewportHeight: 390,
      insets: { top: 8, right: 8, bottom: 8, left: 8 },
    });
    expect(pos.top).toBeGreaterThanOrEqual(8);
    expect(pos.top + pos.maxHeight).toBeLessThanOrEqual(390 - 8);
    expect(pos.left).toBeGreaterThanOrEqual(8);
    expect(pos.left + 220).toBeLessThanOrEqual(844 - 8);
  });

  it('uses clamped placement when both sides are tighter than 120px in a short viewport', () => {
    const pos = computeMenuPosition({
      anchor: { top: 110, right: 350, bottom: 190, left: 306, width: 44, height: 80 },
      menuWidth: 210,
      menuHeight: 260,
      viewportWidth: 390,
      viewportHeight: 300,
      insets: { top: 8, right: 8, bottom: 8, left: 8 },
    });
    expect(pos.placement).toBe('clamped');
    expect(pos.top).toBeGreaterThanOrEqual(8);
    expect(pos.top + pos.maxHeight).toBeLessThanOrEqual(300 - 8);
    expect(pos.maxHeight).toBeGreaterThanOrEqual(200);
  });

  it('handles zero-sized jsdom rects safely without NaN', () => {
    const pos = computeMenuPosition({
      anchor: { top: 0, right: 0, bottom: 0, left: 0, width: 0, height: 0 },
      menuWidth: 210,
      menuHeight: 0,
      viewportWidth: 1024,
      viewportHeight: 768,
    });
    expect(Number.isFinite(pos.top)).toBe(true);
    expect(Number.isFinite(pos.left)).toBe(true);
    expect(Number.isFinite(pos.maxHeight)).toBe(true);
    expect(pos.maxHeight).toBeGreaterThan(0);
  });
});

describe('OverflowMenu portal and interaction safety', () => {
  it('portals menu to document.body outside clipping card and blocks event bubbling to parent row', () => {
    const rowClick = vi.fn();
    const rowPointerDown = vi.fn();
    const renameClick = vi.fn();
    const disabledClick = vi.fn();

    const items: DropdownMenuItemDef[] = [
      { id: 'rename', label: 'Rename', onClick: renameClick },
      { id: 'up', label: 'Move up', disabled: true, onClick: disabledClick },
    ];

    render(
      <div className="mf-card" data-testid="clipping-card">
        <div
          className="mf-row"
          role="button"
          tabIndex={0}
          onClick={rowClick}
          onPointerDown={rowPointerDown}
        >
          <span>Favorite row</span>
          <OverflowMenu items={items} label="Row actions" />
        </div>
      </div>,
    );

    const trigger = screen.getByRole('button', { name: 'Row actions' });
    fireEvent.click(trigger);

    const menu = screen.getByRole('menu');
    expect(menu).toBeTruthy();
    expect(menu.classList.contains('mf-menu-ready')).toBe(true);
    // Must be portaled directly under document.body, NOT inside .mf-card
    const card = screen.getByTestId('clipping-card');
    expect(card.contains(menu)).toBe(false);
    expect(document.body.contains(menu)).toBe(true);

    // Clicking disabled item must not fire callback or bubble to parent row
    const disabledItem = screen.getByRole('menuitem', { name: 'Move up' });
    fireEvent.pointerDown(disabledItem);
    fireEvent.click(disabledItem);
    expect(disabledClick).not.toHaveBeenCalled();
    expect(rowClick).not.toHaveBeenCalled();
    expect(rowPointerDown).not.toHaveBeenCalled();

    // Clicking backdrop closes menu without triggering parent row click
    fireEvent.click(screen.getByTestId('overflow-menu-backdrop'));
    expect(screen.queryByRole('menu')).toBeNull();
    expect(rowClick).not.toHaveBeenCalled();

    // Re-open and invoke Rename
    fireEvent.click(trigger);
    fireEvent.click(screen.getByRole('menuitem', { name: 'Rename' }));
    expect(renameClick).toHaveBeenCalledTimes(1);
    expect(screen.queryByRole('menu')).toBeNull();
    expect(rowClick).not.toHaveBeenCalled();
  });

  it('closes on Escape and on hardware Back handler via AppProvider', () => {
    const platform = createMockPlatform({ platform: 'android' });
    let invokeBack: (() => boolean) | null = null;

    function Harness() {
      const { handleBack } = useApp();
      invokeBack = handleBack;
      return (
        <OverflowMenu
          label="Harness menu"
          items={[{ id: 'one', label: 'Action One', onClick: vi.fn() }]}
        />
      );
    }

    render(
      <AppProvider platform={platform}>
        <Harness />
      </AppProvider>,
    );

    const trigger = screen.getByRole('button', { name: 'Harness menu' });
    fireEvent.click(trigger);
    expect(screen.getByRole('menu')).toBeTruthy();

    fireEvent.keyDown(window, { key: 'Escape' });
    expect(screen.queryByRole('menu')).toBeNull();
    expect(document.activeElement).toBe(trigger);

    fireEvent.click(trigger);
    expect(screen.getByRole('menu')).toBeTruthy();

    let handled = false;
    act(() => {
      handled = invokeBack?.() ?? false;
    });
    expect(handled).toBe(true);
    expect(screen.queryByRole('menu')).toBeNull();
  });

  it('moves focus into portaled menu, supports arrow/Home/End navigation, and closes on Tab or tab switch', () => {
    const platform = createMockPlatform({ platform: 'android' });
    let switchTab: ((tab: 'BROWSE' | 'TRANSFER' | 'SETTINGS') => void) | null = null;

    function Harness() {
      const { selectTab } = useApp();
      switchTab = selectTab;
      return (
        <OverflowMenu
          label="Keyboard menu"
          items={[
            { id: 'disabled-first', label: 'Disabled First', disabled: true, onClick: vi.fn() },
            { id: 'alpha', label: 'Alpha', onClick: vi.fn() },
            { id: 'beta', label: 'Beta', onClick: vi.fn() },
            { id: 'gamma', label: 'Gamma', onClick: vi.fn() },
          ]}
        />
      );
    }

    render(
      <AppProvider platform={platform}>
        <Harness />
      </AppProvider>,
    );

    const trigger = screen.getByRole('button', { name: 'Keyboard menu' });
    fireEvent.click(trigger);

    const menu = screen.getByRole('menu');
    const alpha = screen.getByRole('menuitem', { name: 'Alpha' });
    const beta = screen.getByRole('menuitem', { name: 'Beta' });
    const gamma = screen.getByRole('menuitem', { name: 'Gamma' });

    // First enabled item receives focus automatically
    expect(document.activeElement).toBe(alpha);

    fireEvent.keyDown(menu, { key: 'ArrowDown' });
    expect(document.activeElement).toBe(beta);

    fireEvent.keyDown(menu, { key: 'End' });
    expect(document.activeElement).toBe(gamma);

    fireEvent.keyDown(menu, { key: 'ArrowDown' });
    expect(document.activeElement).toBe(alpha);

    fireEvent.keyDown(menu, { key: 'ArrowUp' });
    expect(document.activeElement).toBe(gamma);

    fireEvent.keyDown(menu, { key: 'Home' });
    expect(document.activeElement).toBe(alpha);

    // Tab closes menu and returns focus to trigger instead of escaping behind backdrop
    fireEvent.keyDown(menu, { key: 'Tab' });
    expect(screen.queryByRole('menu')).toBeNull();
    expect(document.activeElement).toBe(trigger);

    // Escape pressed directly on a focused menuitem closes menu and restores trigger focus
    fireEvent.click(trigger);
    const focusedAlpha = screen.getByRole('menuitem', { name: 'Alpha' });
    expect(document.activeElement).toBe(focusedAlpha);
    fireEvent.keyDown(focusedAlpha, { key: 'Escape' });
    expect(screen.queryByRole('menu')).toBeNull();
    expect(document.activeElement).toBe(trigger);

    // Programmatic tab switch closes open menu automatically
    fireEvent.click(trigger);
    expect(screen.getByRole('menu')).toBeTruthy();
    act(() => {
      switchTab?.('TRANSFER');
    });
    expect(screen.queryByRole('menu')).toBeNull();
  });
});
