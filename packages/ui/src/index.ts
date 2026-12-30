import { createElement, StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import './app/Theme.css';

export interface MiniFileAppProps {
  onBootReady?: () => void;
}

/**
 * Phase 0 bootstrap shell; replaced by the full Material Charcoal UI in Phase 1 (@minifile/ui).
 */
export function MiniFileApp({ onBootReady }: MiniFileAppProps) {
  if (onBootReady) {
    queueMicrotask(onBootReady);
  }
  return createElement('main', { id: 'minifile-app', 'data-phase': 'bootstrap' }, 'Files');
}

export function mountMiniFileApp(container: HTMLElement, props?: MiniFileAppProps): () => void {
  const root = createRoot(container);
  root.render(createElement(StrictMode, null, createElement(MiniFileApp, props ?? {})));
  return () => root.unmount();
}
