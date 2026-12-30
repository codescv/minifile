import { createElement, StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import './app/Theme.css';
import { MiniFileApp, type MiniFileAppProps } from './app/App.js';

export { MiniFileApp, type MiniFileAppProps } from './app/App.js';
export { AppProvider, applyDynamicPaletteToRoot, useApp } from './app/AppContext.js';
export * from './app/tab-pager-sync.js';
export * from './app/navigation-store.js';
export * from './i18n/index.js';

export function mountMiniFileApp(container: HTMLElement, props?: MiniFileAppProps): () => void {
  const root = createRoot(container);
  root.render(createElement(StrictMode, null, createElement(MiniFileApp, props ?? {})));
  return () => root.unmount();
}
