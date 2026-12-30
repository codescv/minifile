import { defineConfig, devices } from '@playwright/test';

const DEV_SERVER_URL = 'http://127.0.0.1:5173';

export default defineConfig({
  testDir: './e2e',
  fullyParallel: true,
  forbidOnly: Boolean(process.env.CI),
  retries: process.env.CI ? 1 : 0,
  reporter: [['list'], ['html', { open: 'never' }]],
  use: {
    baseURL: DEV_SERVER_URL,
    trace: 'on-first-retry',
  },
  projects: [
    {
      name: 'mobile-portrait',
      use: {
        ...devices['Pixel 7'],
        viewport: { width: 390, height: 844 },
      },
    },
    {
      name: 'mobile-landscape',
      use: {
        ...devices['Pixel 7'],
        viewport: { width: 844, height: 390 },
      },
    },
  ],
  webServer: {
    command: 'pnpm --filter @minifile/ui dev -- --host 127.0.0.1 --port 5173 --strictPort',
    url: DEV_SERVER_URL,
    reuseExistingServer: !process.env.CI,
    timeout: 60_000,
  },
});
