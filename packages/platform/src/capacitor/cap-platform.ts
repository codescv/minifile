/**
 * Live Capacitor 8 `MiniFilePlatform` facade wiring all 5 native plugins
 * (`MiniFileVfs`, `MiniFileGallery`, `MiniFileTransfer`, `MiniFileSystem`, `MiniFileOta`)
 * and `@capacitor/app` lifecycle / back-button hooks.
 */

import type { MiniFilePlatform, PluginListenerHandle } from '../contracts.js';
import {
  CapacitorApp,
  MiniFileGallery,
  MiniFileOta,
  MiniFileSystem,
  MiniFileTransfer,
  MiniFileVfs,
  isCapacitorNativeRuntime,
} from './cap-plugins.js';

export interface NativeAppLifecycleHooks {
  onBackButton?: () => boolean | Promise<boolean>;
  onAppStateChange?: (isActive: boolean) => void;
  onAppUrlOpen?: (url: string) => void;
}

export function createCapacitorPlatform(): MiniFilePlatform {
  return {
    isNative: isCapacitorNativeRuntime(),
    vfs: MiniFileVfs,
    gallery: MiniFileGallery,
    transfer: MiniFileTransfer,
    system: MiniFileSystem,
    ota: MiniFileOta,
  };
}

/**
 * Registers `@capacitor/app` listeners when running inside a native Capacitor WebView.
 * Returns a cleanup callback that removes all registered listeners.
 */
export function attachCapacitorAppListeners(hooks: NativeAppLifecycleHooks): () => void {
  if (!isCapacitorNativeRuntime()) {
    return () => {};
  }
  const handles: PluginListenerHandle[] = [];
  let disposed = false;

  const track = (promise: Promise<PluginListenerHandle>) => {
    void promise
      .then((handle) => {
        if (disposed) {
          void handle.remove();
        } else {
          handles.push(handle);
        }
      })
      .catch(() => {
        // Optional native App plugin listener unavailable in non-native harness.
      });
  };

  if (hooks.onBackButton) {
    const onBack = hooks.onBackButton;
    track(
      CapacitorApp.addListener('backButton', () => {
        void Promise.resolve(onBack()).then((handled) => {
          if (!handled) {
            void CapacitorApp.minimizeApp().catch(() => {});
          }
        });
      }),
    );
  }

  if (hooks.onAppStateChange) {
    const onState = hooks.onAppStateChange;
    track(
      CapacitorApp.addListener('appStateChange', (ev) => {
        onState(Boolean(ev.isActive));
      }),
    );
  }

  if (hooks.onAppUrlOpen) {
    const onUrl = hooks.onAppUrlOpen;
    track(
      CapacitorApp.addListener('appUrlOpen', (ev) => {
        if (ev.url) onUrl(ev.url);
      }),
    );
  }

  return () => {
    disposed = true;
    for (const h of handles) {
      void h.remove().catch(() => {});
    }
    handles.length = 0;
  };
}
