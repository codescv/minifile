import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import { fileURLToPath } from 'node:url';

const here = fileURLToPath(new URL('.', import.meta.url));

/** Builds the shared native WebView bundle into packages/host-android/www (reused by host-ios). */
export default defineConfig({
  root: here,
  plugins: [react()],
  worker: {
    format: 'es',
  },
  build: {
    outDir: '../www',
    emptyOutDir: true,
    assetsInlineLimit: 0,
    sourcemap: false,
    target: 'es2022',
  },
  server: { port: 5175 },
});
