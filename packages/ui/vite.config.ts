import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import { fileURLToPath } from 'node:url';

const devRoot = fileURLToPath(new URL('./dev', import.meta.url));

export default defineConfig({
  root: devRoot,
  plugins: [react()],
  worker: {
    format: 'es',
  },
  build: {
    outDir: '../dist',
    emptyOutDir: true,
    assetsInlineLimit: 0,
    target: 'es2022',
  },
  server: { port: 5173 },
});
