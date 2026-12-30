import { mountMiniFileApp } from '@minifile/ui';

// Native builds NEVER register a Service Worker; all I/O runs through Capacitor plugins.
const container = document.getElementById('root');
if (container) {
  mountMiniFileApp(container);
}
