import { mountMiniFileApp } from '@minifile/ui';

// Native WebView entrypoint (shared by Android host-android & iOS host-ios via `pnpm ios:prepare`).
// NEVER registers a Service Worker; all storage, media, and network I/O run through Capacitor plugins.
const container = document.getElementById('root');
if (container) {
  mountMiniFileApp(container);
}
