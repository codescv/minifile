import { defineConfig } from 'vitest/config';

/**
 * Root Vitest config. Each workspace package owns its own vitest.config.ts
 * so `pnpm test` runs all packages and `pnpm --filter <pkg> test` runs one.
 */
export default defineConfig({
  test: {
    projects: ['packages/*'],
    passWithNoTests: true,
    coverage: {
      provider: 'v8',
      reporter: ['text', 'html'],
      include: ['packages/*/src/**/*.ts', 'packages/*/src/**/*.tsx'],
      exclude: ['**/*.test.*', '**/index.ts', '**/types.ts'],
    },
  },
});
