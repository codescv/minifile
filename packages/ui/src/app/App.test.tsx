import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it } from 'vitest';
import { createMockPlatform } from '@minifile/platform';
import { MiniFileApp } from './App.js';

afterEach(() => {
  cleanup();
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
});
