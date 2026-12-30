import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createMockPlatform } from '@minifile/platform';
import { MiniFileApp } from './App.js';

const originalMatchMedia = window.matchMedia;

afterEach(() => {
  cleanup();
  delete window.__minifileNativeSystemDark;
  delete window.__minifileOnNativeSystemDarkChange;
  window.matchMedia = originalMatchMedia;
  document.documentElement.removeAttribute('data-theme');
});

describe('MiniFileApp platform capability gating & shell integration', () => {
  it('renders Android APK updater controls when hasAndroidApkUpdater is true', async () => {
    const platform = createMockPlatform({ platform: 'android' });
    render(<MiniFileApp platform={platform} />);

    await waitFor(() => expect(screen.getByTestId('storage-home-screen')).toBeTruthy());

    fireEvent.click(screen.getByTestId('nav-tab-settings'));
    await waitFor(() => expect(screen.getByTestId('check-apk-update-btn')).toBeTruthy());
    expect(screen.getByTestId('web-ota-status-line')).toBeTruthy();
    expect(screen.getByTestId('nomedia-overview-btn')).toBeTruthy();
  });

  it('hides manual APK updater and .nomedia tools on iOS while keeping passive Web OTA line', async () => {
    const platform = createMockPlatform({ platform: 'ios' });
    render(<MiniFileApp platform={platform} />);

    await waitFor(() => expect(screen.getByTestId('storage-home-screen')).toBeTruthy());

    fireEvent.click(screen.getByTestId('nav-tab-settings'));
    await waitFor(() => expect(screen.getByTestId('web-ota-status-line')).toBeTruthy());
    expect(screen.queryByTestId('check-apk-update-btn')).toBeNull();
    expect(screen.queryByTestId('android-apk-updater-section')).toBeNull();
    expect(screen.queryByTestId('nomedia-overview-btn')).toBeNull();
  });

  it('switches language live to Chinese and Japanese in Settings', async () => {
    const platform = createMockPlatform({ platform: 'android' });
    render(<MiniFileApp platform={platform} />);

    await waitFor(() => expect(screen.getByTestId('nav-tab-settings')).toBeTruthy());
    fireEvent.click(screen.getByTestId('nav-tab-settings'));

    fireEvent.click(screen.getByTestId('lang-chip-zh'));
    await waitFor(() => expect(screen.getByTestId('nav-tab-browse').textContent).toContain('浏览'));

    fireEvent.click(screen.getByTestId('lang-chip-ja'));
    await waitFor(() => expect(screen.getByTestId('nav-tab-browse').textContent).toContain('ブラウズ'));
  });

  it('honors authoritative Android native system dark state (post-mount push & dynamicColor) even if matchMedia disagrees', async () => {
    let mediaHandler: ((ev: MediaQueryListEvent) => void) | null = null;
    window.matchMedia = vi.fn().mockImplementation((query: string) => ({
      matches: query.includes('dark'), // simulate stale WebView reporting dark in light mode
      media: query,
      onchange: null,
      addEventListener: (_event: string, cb: (ev: MediaQueryListEvent) => void) => {
        mediaHandler = cb;
      },
      removeEventListener: () => {
        mediaHandler = null;
      },
      addListener: () => {},
      removeListener: () => {},
      dispatchEvent: () => false,
    }));

    const platform = createMockPlatform({ platform: 'android', themeMode: 'SYSTEM', dynamicColor: true });
    const barSpy = vi.spyOn(platform.system, 'setSystemBarTheme');

    // Mount with __minifileNativeSystemDark initially undefined (post-mount injection order)
    render(<MiniFileApp platform={platform} />);
    await waitFor(() => expect(screen.getByTestId('storage-home-screen')).toBeTruthy());

    // Push authoritative Android light state post-mount
    act(() => {
      window.__minifileNativeSystemDark = false;
      window.__minifileOnNativeSystemDarkChange?.(false);
    });
    await waitFor(() => expect(document.documentElement.dataset.theme).toBe('light'));
    expect(barSpy).toHaveBeenLastCalledWith({ dark: false });
    await waitFor(() =>
      expect(document.documentElement.style.getPropertyValue('--mf-bg')).toBe('#FAF9FD'),
    );

    // Stale WebView media-query change should be ignored while native signal is authoritative
    act(() => {
      mediaHandler?.({ matches: true } as MediaQueryListEvent);
    });
    expect(document.documentElement.dataset.theme).toBe('light');

    // Live native OS dark/light toggle updates theme, bars, and Material You dynamic tokens immediately
    act(() => {
      window.__minifileNativeSystemDark = true;
      window.__minifileOnNativeSystemDarkChange?.(true);
    });
    await waitFor(() => expect(document.documentElement.dataset.theme).toBe('dark'));
    expect(barSpy).toHaveBeenLastCalledWith({ dark: true });
    await waitFor(() =>
      expect(document.documentElement.style.getPropertyValue('--mf-bg')).toBe('#1E1F24'),
    );

    act(() => {
      window.__minifileNativeSystemDark = false;
      window.__minifileOnNativeSystemDarkChange?.(false);
    });
    await waitFor(() => expect(document.documentElement.dataset.theme).toBe('light'));
    expect(barSpy).toHaveBeenLastCalledWith({ dark: false });
    await waitFor(() =>
      expect(document.documentElement.style.getPropertyValue('--mf-bg')).toBe('#FAF9FD'),
    );
  });

  it('continues following matchMedia in SYSTEM mode when no native override is injected (iOS/browser)', async () => {
    let mediaHandler: ((ev: MediaQueryListEvent) => void) | null = null;
    window.matchMedia = vi.fn().mockImplementation((query: string) => ({
      matches: false,
      media: query,
      onchange: null,
      addEventListener: (_event: string, cb: (ev: MediaQueryListEvent) => void) => {
        mediaHandler = cb;
      },
      removeEventListener: () => {
        mediaHandler = null;
      },
      addListener: () => {},
      removeListener: () => {},
      dispatchEvent: () => false,
    }));

    const platform = createMockPlatform({ platform: 'ios', themeMode: 'SYSTEM' });
    render(<MiniFileApp platform={platform} />);
    await waitFor(() => expect(screen.getByTestId('storage-home-screen')).toBeTruthy());
    expect(document.documentElement.dataset.theme).toBe('light');

    act(() => {
      mediaHandler?.({ matches: true } as MediaQueryListEvent);
    });
    await waitFor(() => expect(document.documentElement.dataset.theme).toBe('dark'));
  });
});
