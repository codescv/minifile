package com.minifile.explorer

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.WindowManager
import android.webkit.ServiceWorkerClient
import android.webkit.ServiceWorkerController
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import androidx.activity.OnBackPressedCallback
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.webkit.ScriptHandler
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import com.getcapacitor.Bridge
import com.getcapacitor.BridgeActivity
import com.getcapacitor.BridgeWebViewClient
import com.getcapacitor.ServerPath
import com.getcapacitor.WebViewListener
import com.minifile.explorer.bridge.DynamicPaletteResolver
import com.minifile.explorer.bridge.MiniFileFileAccessGuard
import com.minifile.explorer.bridge.MiniFileGalleryPlugin
import com.minifile.explorer.bridge.MiniFileOtaPlugin
import com.minifile.explorer.bridge.MiniFileOtaRuntime
import com.minifile.explorer.bridge.MiniFileStreamHandler
import com.minifile.explorer.bridge.MiniFileSystemPlugin
import com.minifile.explorer.bridge.MiniFileTransferPlugin
import com.minifile.explorer.bridge.MiniFileVfsPlugin
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.model.ThemeMode
import com.minifile.explorer.data.AndroidVolumeProvider
import com.minifile.explorer.data.share.ShareIntentExtractor
import com.minifile.explorer.data.update.InstallLaunchResult
import com.minifile.explorer.di.AppContainer
import com.minifile.explorer.di.DeepLinkTransferEvent
import com.minifile.explorer.di.PendingTabIntent
import com.minifile.explorer.di.ToastPayload
import com.minifile.explorer.ota.VibeOtaWatchdog
import com.minifile.explorer.service.VolumeChangeReceiver
import kotlinx.coroutines.launch
import java.io.ByteArrayInputStream
import java.io.File
import java.nio.charset.StandardCharsets
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Capacitor 8 Android host activity for MiniFile (`Files`) v2.0.0.
 *
 * - Registers all 5 native plugins (`MiniFileVfs`, `MiniFileGallery`, `MiniFileTransfer`,
 *   `MiniFileSystem`, `MiniFileOta`).
 * - Boots signed ECDSA P-256 passive Web OTA with watchdog auto-rollback.
 * - Intercepts `https://localhost/_minifile_stream_/` via [MiniFileStreamHandler] and guards
 *   local paths & Service Workers (`403`) via [MiniFileFileAccessGuard].
 * - Injects `--safe-area-inset-{top,right,bottom,left}` CSS custom properties.
 * - Routes hardware/gesture Back to `window.__minifileHandleBack()`.
 * - Handles `ACTION_SEND`/`ACTION_SEND_MULTIPLE`, `open_tab` intents, `onConfigurationChanged`
 *   Material You dynamic palette updates, and `DirectInstallCoordinator` auto-resume on `onResume()`.
 */
class MainActivity : BridgeActivity() {

    companion object {
        private const val COLOR_BG_DARK = 0xFF1E1F24.toInt()
        private const val COLOR_BG_LIGHT = 0xFFFAF9FD.toInt()

        internal fun isNightUiMode(uiMode: Int): Boolean =
            (uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES

        internal fun resolveEffectiveDarkTheme(themeMode: ThemeMode, uiMode: Int): Boolean = when (themeMode) {
            ThemeMode.DARK -> true
            ThemeMode.LIGHT -> false
            ThemeMode.SYSTEM -> isNightUiMode(uiMode)
        }

        internal fun buildSystemThemeSyncScript(isSystemDark: Boolean): String =
            "(function(){window.__minifileNativeSystemDark=$isSystemDark;" +
                "if(typeof window.__minifileOnNativeSystemDarkChange==='function'){" +
                "try{window.__minifileOnNativeSystemDarkChange($isSystemDark);}catch(e){}" +
                "}})();"
    }

    private val container: AppContainer
        get() = (application as MiniFileApplication).container

    private lateinit var streamHandler: MiniFileStreamHandler
    private var unregisterVolumeReceiver: (() -> Unit)? = null

    private var safeTopDp = 0f
    private var safeRightDp = 0f
    private var safeBottomDp = 0f
    private var safeLeftDp = 0f

    @Volatile
    private var activeOtaDir: File? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val otaReadyConfirmed = AtomicBoolean(false)
    private var otaReadyCallback: Runnable? = null
    private var systemThemeScriptHandler: ScriptHandler? = null

    private lateinit var permissionLauncher: ActivityResultLauncher<Array<String>>
    private var pendingPermissionCallback: ((Map<String, Boolean>) -> Unit)? = null

    private val otaWatchdog = VibeOtaWatchdog(
        SystemClock::elapsedRealtime,
        object : VibeOtaWatchdog.Scheduler {
            override fun postDelayed(runnable: Runnable, delayMs: Long) {
                mainHandler.postDelayed(runnable, delayMs)
            }

            override fun removeCallbacks(runnable: Runnable) {
                mainHandler.removeCallbacks(runnable)
            }
        },
        Runnable { handleOtaWatchdogTimeout() },
    )

    override fun onCreate(savedInstanceState: Bundle?) {
        streamHandler = MiniFileStreamHandler(applicationContext, container)

        permissionLauncher = registerForActivityResult(
            ActivityResultContracts.RequestMultiplePermissions(),
        ) { results ->
            val cb = pendingPermissionCallback
            pendingPermissionCallback = null
            cb?.invoke(results)
        }

        registerPlugin(MiniFileVfsPlugin::class.java)
        registerPlugin(MiniFileGalleryPlugin::class.java)
        registerPlugin(MiniFileTransferPlugin::class.java)
        registerPlugin(MiniFileSystemPlugin::class.java)
        registerPlugin(MiniFileOtaPlugin::class.java)

        val otaLaunch = MiniFileOtaRuntime.prepareLaunchOnce(applicationContext)
        activeOtaDir = otaLaunch.otaDirectory
        if (otaLaunch.otaDirectory != null) {
            bridgeBuilder.setServerPath(
                ServerPath(ServerPath.PathType.BASE_PATH, otaLaunch.otaDirectory.absolutePath),
            )
        } else {
            bridgeBuilder.setServerPath(
                ServerPath(ServerPath.PathType.ASSET_PATH, Bridge.DEFAULT_WEB_ASSET_DIR),
            )
        }
        otaReadyConfirmed.set(!otaLaunch.needsConfirmation)
        otaReadyCallback = Runnable {
            otaReadyConfirmed.set(true)
            mainHandler.post { otaWatchdog.disarm() }
            MiniFileOtaRuntime.triggerPassiveSyncOnce(applicationContext)
        }
        MiniFileOtaRuntime.setOnAppReadyCallback(otaReadyCallback)

        super.onCreate(savedInstanceState)

        if (otaLaunch.needsConfirmation && !otaReadyConfirmed.get()) {
            otaWatchdog.arm(
                MiniFileOtaRuntime.getManager(applicationContext).config.watchdogTimeoutMs,
            )
        }

        onBackPressedDispatcher.addCallback(
            this,
            object : OnBackPressedCallback(true) {
                override fun handleOnBackPressed() {
                    dispatchBackToWebView()
                }
            },
        )

        setupEdgeToEdgeAndSafeArea()

        bridge?.let { b ->
            val initialDark = resolveEffectiveDark()
            b.addWebViewListener(
                object : WebViewListener() {
                    override fun onPageCommitVisible(view: WebView, url: String) {
                        syncSafeAreaCssVars()
                        syncSystemThemeToWebView()
                    }

                    override fun onPageLoaded(view: WebView) {
                        syncSafeAreaCssVars()
                        syncSystemThemeToWebView()
                    }
                },
            )
            b.webView?.let { wv ->
                wv.setBackgroundColor(if (initialDark) COLOR_BG_DARK else COLOR_BG_LIGHT)
                wv.postDelayed(
                    {
                        if (isFinishing || isDestroyed) return@postDelayed
                        syncSafeAreaCssVars()
                        syncSystemThemeToWebView()
                    },
                    150,
                )
                wv.postDelayed(
                    {
                        if (isFinishing || isDestroyed) return@postDelayed
                        syncSafeAreaCssVars()
                        syncSystemThemeToWebView()
                    },
                    600,
                )
            }
        }

        unregisterVolumeReceiver = VolumeChangeReceiver.register(this) {
            container.appScope.launch { container.volumeProvider.refresh() }
        }
        container.appScope.launch { container.volumeProvider.refresh() }
        container.updateManager.checkOnStartupIfDue()

        handleLaunchIntent(intent, isFreshLaunch = savedInstanceState == null)
    }

    override fun load() {
        super.load()
        val b = bridge ?: return
        if (b.webView != null) {
            b.webViewClient = object : BridgeWebViewClient(b) {
                override fun shouldInterceptRequest(
                    view: WebView,
                    request: WebResourceRequest,
                ): WebResourceResponse? {
                    val custom = interceptLocalRequest(request)
                    if (custom != null) return custom
                    return super.shouldInterceptRequest(view, request)
                }
            }
            installGuardedServiceWorkerClient()
            installDocumentStartSystemThemeScript(isNightUiMode(resources.configuration.uiMode))
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleLaunchIntent(intent, isFreshLaunch = true)
    }

    override fun onStart() {
        super.onStart()
        if (!otaReadyConfirmed.get()) {
            otaWatchdog.resume()
        }
        container.blePeerCoordinator.acquirePresence()
        container.peerDiscoveryHolder.setForeground(true)
        container.galleryController.setForeground(true)
    }

    override fun onStop() {
        otaWatchdog.pause()
        container.galleryController.setForeground(false)
        container.peerDiscoveryHolder.setForeground(false)
        container.blePeerCoordinator.releasePresence()
        super.onStop()
    }

    override fun onResume() {
        super.onResume()
        window?.let { ViewCompat.requestApplyInsets(it.decorView) }
        syncSafeAreaCssVars()
        syncSystemThemeToWebView()

        val hasAllFiles = AndroidVolumeProvider.hasAllFilesAccess(this)
        val hasMediaLoc = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ContextCompat.checkSelfPermission(this, Manifest.permission.ACCESS_MEDIA_LOCATION) ==
                PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        container.storagePermissionEvents.tryEmit(hasAllFiles to hasMediaLoc)

        container.blePeerCoordinator.restartRadios()
        container.peerDiscoveryHolder.onAppResumed()

        // Preserve DirectInstallCoordinator auto-resume when user returns from Unknown Sources settings
        val resumedInstall = container.updateManager.onHostResume(this)
        if (resumedInstall is InstallLaunchResult.Failed) {
            container.toastEvents.tryEmit(ToastPayload(resumedInstall.message))
        }

        container.appScope.launch { container.volumeProvider.refresh() }
        container.directoryInvalidations.tryEmit(null)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        val locale = newConfig.locales[0] ?: Locale.getDefault()
        AppI18n.onSystemLocaleChanged(locale)
        val systemDark = isNightUiMode(newConfig.uiMode)
        installDocumentStartSystemThemeScript(systemDark)
        syncSystemThemeToWebView(systemDark)
        setSystemBarAppearance(resolveEffectiveDark(newConfig))
        // Emit updated Android 12+ Material You palette tokens on theme/wallpaper/config changes
        container.dynamicPaletteEvents.tryEmit(DynamicPaletteResolver.resolve(this))
        window?.let { ViewCompat.requestApplyInsets(it.decorView) }
        syncSafeAreaCssVars()
    }

    override fun onDestroy() {
        runCatching { systemThemeScriptHandler?.remove() }
        systemThemeScriptHandler = null
        otaWatchdog.disarm()
        MiniFileOtaRuntime.clearOnAppReadyCallback(otaReadyCallback)
        otaReadyCallback = null
        unregisterVolumeReceiver?.invoke()
        unregisterVolumeReceiver = null
        super.onDestroy()
    }

    fun requestRuntimePermissions(
        permissions: Array<String>,
        callback: (Map<String, Boolean>) -> Unit,
    ) {
        mainHandler.post {
            pendingPermissionCallback = callback
            runCatching { permissionLauncher.launch(permissions) }.onFailure {
                pendingPermissionCallback = null
                callback(emptyMap())
            }
        }
    }

    fun setSystemBarAppearance(dark: Boolean) {
        mainHandler.post {
            val w = window ?: return@post
            val controller = WindowCompat.getInsetsController(w, w.decorView)
            controller.isAppearanceLightStatusBars = !dark
            controller.isAppearanceLightNavigationBars = !dark
            val bg = if (dark) COLOR_BG_DARK else COLOR_BG_LIGHT
            w.decorView.setBackgroundColor(bg)
            bridge?.webView?.setBackgroundColor(bg)
        }
    }

    fun setKeepScreenOnFlag(enabled: Boolean) {
        mainHandler.post {
            val w = window ?: return@post
            if (enabled) {
                w.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            } else {
                w.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            }
        }
    }

    private fun setupEdgeToEdgeAndSafeArea() {
        val w = window ?: return
        WindowCompat.setDecorFitsSystemWindows(w, false)
        @Suppress("DEPRECATION")
        w.statusBarColor = Color.TRANSPARENT
        @Suppress("DEPRECATION")
        w.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            w.isStatusBarContrastEnforced = false
            w.isNavigationBarContrastEnforced = false
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val lp = w.attributes
            lp.layoutInDisplayCutoutMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            } else {
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
            w.attributes = lp
        }
        val initialDark = resolveEffectiveDark()
        val insetsController = WindowCompat.getInsetsController(w, w.decorView)
        insetsController.isAppearanceLightStatusBars = !initialDark
        insetsController.isAppearanceLightNavigationBars = !initialDark
        w.decorView.setBackgroundColor(if (initialDark) COLOR_BG_DARK else COLOR_BG_LIGHT)
        val decorView = w.decorView
        val content = findViewById<android.view.View>(android.R.id.content)
        content?.setPadding(0, 0, 0, 0)

        ViewCompat.setOnApplyWindowInsetsListener(decorView) { v, windowInsets ->
            val bars = windowInsets.getInsets(
                WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout(),
            )
            val ime = windowInsets.getInsets(WindowInsetsCompat.Type.ime())
            val kbVisible = windowInsets.isVisible(WindowInsetsCompat.Type.ime())
            val density = resources.displayMetrics.density.let { if (it > 0f) it else 1f }
            safeTopDp = bars.top / density
            safeRightDp = bars.right / density
            safeBottomDp = (if (kbVisible) 0 else bars.bottom) / density
            safeLeftDp = bars.left / density

            val imePadBottom = if (kbVisible && ime.bottom > bars.bottom) ime.bottom else 0
            v.setPadding(0, 0, 0, imePadBottom)
            content?.setPadding(0, 0, 0, 0)
            syncSafeAreaCssVars()

            WindowInsetsCompat.Builder(windowInsets)
                .setInsets(
                    WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout(),
                    Insets.of(0, 0, 0, 0),
                )
                .build()
        }
        ViewCompat.requestApplyInsets(decorView)
    }

    private fun syncSafeAreaCssVars() {
        val wv = bridge?.webView ?: return
        val js = String.format(
            Locale.US,
            "(function(){var d=document.documentElement;if(!d||!d.style)return;var r=d.style;" +
                "r.setProperty('--safe-area-inset-top','%.2fpx');" +
                "r.setProperty('--safe-area-inset-right','%.2fpx');" +
                "r.setProperty('--safe-area-inset-bottom','%.2fpx');" +
                "r.setProperty('--safe-area-inset-left','%.2fpx');" +
                "})();",
            safeTopDp,
            safeRightDp,
            safeBottomDp,
            safeLeftDp,
        )
        wv.post { wv.evaluateJavascript(js, null) }
    }

    private fun resolveEffectiveDark(config: Configuration = resources.configuration): Boolean =
        resolveEffectiveDarkTheme(
            themeMode = container.settingsRepository.settings.value.themeMode,
            uiMode = config.uiMode,
        )

    private fun installDocumentStartSystemThemeScript(isSystemDark: Boolean) {
        val wv = bridge?.webView ?: return
        runCatching {
            systemThemeScriptHandler?.remove()
            systemThemeScriptHandler = null
            if (WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)) {
                systemThemeScriptHandler = WebViewCompat.addDocumentStartJavaScript(
                    wv,
                    "window.__minifileNativeSystemDark=$isSystemDark;",
                    setOf("https://localhost", "http://localhost"),
                )
            }
        }
    }

    private fun syncSystemThemeToWebView(
        isSystemDark: Boolean = isNightUiMode(resources.configuration.uiMode),
    ) {
        val wv = bridge?.webView ?: return
        val js = buildSystemThemeSyncScript(isSystemDark)
        wv.post { wv.evaluateJavascript(js, null) }
    }

    private fun handleOtaWatchdogTimeout() {
        if (otaReadyConfirmed.get() || isFinishing || isDestroyed) return
        val mgr = MiniFileOtaRuntime.getManager(applicationContext)
        val rb = MiniFileOtaRuntime.rollbackUnconfirmedLaunch(applicationContext, "watchdog-timeout")
        if (rb.rolledBack && bridge != null) {
            bridge.webView?.clearCache(true)
            if (rb.targetDirectory != null) {
                activeOtaDir = rb.targetDirectory
                bridge.setServerBasePath(rb.targetDirectory.absolutePath)
            } else {
                activeOtaDir = null
                bridge.setServerAssetPath(Bridge.DEFAULT_WEB_ASSET_DIR)
            }
            if (rb.needsConfirmation) {
                otaWatchdog.arm(mgr.config.watchdogTimeoutMs)
            } else {
                otaReadyConfirmed.set(true)
                otaWatchdog.disarm()
                otaReadyCallback = null
            }
        } else if (!rb.needsConfirmation) {
            otaReadyConfirmed.set(true)
            otaWatchdog.disarm()
            otaReadyCallback = null
        }
    }

    private fun installGuardedServiceWorkerClient() {
        runCatching {
            ServiceWorkerController.getInstance().setServiceWorkerClient(
                object : ServiceWorkerClient() {
                    override fun shouldInterceptRequest(request: WebResourceRequest?): WebResourceResponse? {
                        val url = request?.url ?: return null
                        if (isLocalBridgeHost(url)) {
                            if (!MiniFileFileAccessGuard.isAllowedServiceWorkerPath(
                                    encodedPath = url.encodedPath,
                                    decodedPath = url.path,
                                    activeOtaDir = activeOtaDir,
                                )
                            ) {
                                return buildForbiddenResponse()
                            }
                        }
                        return null
                    }
                },
            )
        }
    }

    private fun isLocalBridgeHost(url: Uri): Boolean {
        val host = url.host ?: return false
        val bridgeHost = bridge?.host ?: "localhost"
        return host.equals(bridgeHost, ignoreCase = true) ||
            host.equals("localhost", ignoreCase = true) ||
            host.equals("127.0.0.1", ignoreCase = true)
    }

    private fun interceptLocalRequest(request: WebResourceRequest?): WebResourceResponse? {
        val url = request?.url ?: return null
        if (!isLocalBridgeHost(url)) return null

        if (MiniFileFileAccessGuard.isStreamRequestPath(url.encodedPath, url.path)) {
            return streamHandler.handleRequest(request)
        }
        if (!MiniFileFileAccessGuard.isAllowedWebViewLocalPath(
                encodedPath = url.encodedPath,
                decodedPath = url.path,
                activeOtaDir = activeOtaDir,
            )
        ) {
            return buildForbiddenResponse()
        }
        return null
    }

    private fun buildForbiddenResponse(): WebResourceResponse {
        val headers = mapOf(
            "Cache-Control" to "no-store",
            "X-Content-Type-Options" to "nosniff",
        )
        return WebResourceResponse(
            "text/plain",
            "UTF-8",
            403,
            "Forbidden",
            headers,
            ByteArrayInputStream("Forbidden".toByteArray(StandardCharsets.UTF_8)),
        )
    }

    private fun dispatchBackToWebView() {
        val wv = bridge?.webView
        if (wv == null) {
            moveTaskToBack(true)
            return
        }
        wv.post {
            wv.evaluateJavascript(
                "(function(){try{return window.__minifileHandleBack?Boolean(window.__minifileHandleBack()):false;}catch(e){return false;}})()",
            ) { result ->
                if (result != "true") {
                    moveTaskToBack(true)
                }
            }
        }
    }

    private fun handleLaunchIntent(intent: Intent?, isFreshLaunch: Boolean) {
        if (intent == null) return
        val launchedFromHistory = (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0

        if (ShareIntentExtractor.isShareAction(intent)) {
            if (!isFreshLaunch || launchedFromHistory) {
                ShareIntentExtractor.extractAndConsume(this, intent)
                setIntent(intent)
                return
            }
            val rawShare = ShareIntentExtractor.extractAndConsume(this, intent)
            setIntent(intent)
            if (rawShare != null) {
                container.incomingShareCoordinator.handleIncomingShare(applicationContext, rawShare)
            }
            return
        }

        if (intent.action == Intent.ACTION_VIEW && isFreshLaunch && !launchedFromHistory) {
            val uri = intent.data
            if (uri != null && uri.scheme.equals("minifile", ignoreCase = true)) {
                val rawLink = uri.toString()
                val kind = container.hotspotJoinOrchestrator.joinFromQr(rawLink)
                val handled = kind != "INVALID"
                val pending = PendingTabIntent(openTab = "TRANSFER")
                container.pendingTabIntent = pending
                container.openTabEvents.tryEmit(pending)
                container.deepLinkTransferEvents.tryEmit(
                    DeepLinkTransferEvent(
                        qrHandled = handled,
                        message = if (handled) "Joining transfer link" else "Unrecognized Files transfer link",
                    ),
                )
                return
            }
        }

        if (BuildConfig.DEBUG) {
            val port = readOptionalIntExtra(intent, "ftp_port")
            val pasvMin = readOptionalIntExtra(intent, "pasv_min")
            val pasvMax = readOptionalIntExtra(intent, "pasv_max")
            if (port != null || pasvMin != null || pasvMax != null) {
                container.settingsRepository.setDebugFtpOverrides(port, pasvMin, pasvMax)
            }
            val httpPort = readOptionalIntExtra(intent, "http_port")
            if (httpPort != null && httpPort in 1024..65535) {
                container.settingsRepository.update { it.copy(httpPort = httpPort) }
            }
        }

        intent.getStringExtra("open_tab")?.trim()?.takeIf { it.isNotEmpty() }?.let { rawTab ->
            val pending = when {
                rawTab.equals("favorites", ignoreCase = true) ->
                    PendingTabIntent(openTab = "BROWSE", openOverlay = "FAVORITES")
                rawTab.equals("transfer", ignoreCase = true) ||
                    rawTab.equals("wireless", ignoreCase = true) ->
                    PendingTabIntent(openTab = "TRANSFER")
                rawTab.equals("settings", ignoreCase = true) ||
                    rawTab.equals("tools", ignoreCase = true) ->
                    PendingTabIntent(openTab = "SETTINGS")
                rawTab.equals("browse", ignoreCase = true) ->
                    PendingTabIntent(openTab = "BROWSE")
                else -> null
            }
            if (pending != null) {
                container.pendingTabIntent = pending
                container.openTabEvents.tryEmit(pending)
            }
        }
    }

    private fun readOptionalIntExtra(intent: Intent, key: String): Int? {
        if (!intent.hasExtra(key)) return null
        val extras = intent.extras ?: return null
        @Suppress("DEPRECATION")
        val raw = extras.get(key)
        return when (raw) {
            is Number -> raw.toInt()
            is String -> raw.trim().toIntOrNull()
            else -> null
        }
    }
}
