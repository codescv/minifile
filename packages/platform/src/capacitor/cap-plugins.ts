/**
 * Capacitor 8 plugin registrations for all 5 native MiniFile plugins.
 *
 * Uses `@capacitor/core`'s `registerPlugin` with zero web fallbacks here
 * (browser/Playwright environments instantiate `createMockPlatform()` instead).
 */

import { Capacitor, registerPlugin } from '@capacitor/core';
import type {
  MiniFileGalleryPlugin,
  MiniFileOtaPlugin,
  MiniFileSystemPlugin,
  MiniFileTransferPlugin,
  MiniFileVfsPlugin,
} from '../contracts.js';

export const MiniFileVfs = registerPlugin<MiniFileVfsPlugin>('MiniFileVfs');
export const MiniFileGallery = registerPlugin<MiniFileGalleryPlugin>('MiniFileGallery');
export const MiniFileTransfer = registerPlugin<MiniFileTransferPlugin>('MiniFileTransfer');
export const MiniFileSystem = registerPlugin<MiniFileSystemPlugin>('MiniFileSystem');
export const MiniFileOta = registerPlugin<MiniFileOtaPlugin>('MiniFileOta');

export interface CapacitorAppBackEvent {
  canGoBack: boolean;
}

export interface CapacitorAppStateEvent {
  isActive: boolean;
}

export interface CapacitorAppUrlOpenEvent {
  url: string;
}

export interface CapacitorAppPluginLite {
  addListener(
    eventName: 'backButton',
    listenerFunc: (event: CapacitorAppBackEvent) => void,
  ): Promise<{ remove: () => Promise<void> }>;
  addListener(
    eventName: 'appStateChange',
    listenerFunc: (event: CapacitorAppStateEvent) => void,
  ): Promise<{ remove: () => Promise<void> }>;
  addListener(
    eventName: 'appUrlOpen',
    listenerFunc: (event: CapacitorAppUrlOpenEvent) => void,
  ): Promise<{ remove: () => Promise<void> }>;
  minimizeApp(): Promise<void>;
  exitApp(): Promise<void>;
}

export const CapacitorApp = registerPlugin<CapacitorAppPluginLite>('App');

export function isCapacitorNativeRuntime(): boolean {
  try {
    return Capacitor.isNativePlatform();
  } catch {
    return false;
  }
}

export function getCapacitorPlatformName(): 'android' | 'ios' | 'web' {
  try {
    const p = Capacitor.getPlatform();
    if (p === 'android' || p === 'ios') return p;
    return 'web';
  } catch {
    return 'web';
  }
}
