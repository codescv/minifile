import type { CapacitorConfig } from '@capacitor/cli';

const config: CapacitorConfig = {
  appId: 'com.minifile.explorer',
  appName: 'Files',
  webDir: 'www',
  android: {
    allowMixedContent: false,
    minWebViewVersion: 91,
    // Disable Capacitor's unguarded ServiceWorkerController bridge so Service Workers
    // cannot bypass MainActivity's WebViewClient / ServiceWorkerClient path guards.
    resolveServiceWorkerRequests: false,
    webContentsDebuggingEnabled: false,
  },
  server: {
    androidScheme: 'https',
  },
  plugins: {
    // Disabled intentionally: all remote I/O executes in proven native Kotlin/Swift engines.
    CapacitorHttp: { enabled: false },
    SystemBars: { insetsHandling: 'disable' },
  },
};

export default config;
