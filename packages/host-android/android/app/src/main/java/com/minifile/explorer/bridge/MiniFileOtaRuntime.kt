package com.minifile.explorer.bridge

import android.app.Activity
import android.content.Context
import com.getcapacitor.plugin.WebView
import com.minifile.explorer.core.diag.Diag
import com.minifile.explorer.ota.VibeOtaConfig
import com.minifile.explorer.ota.VibeOtaHttp
import com.minifile.explorer.ota.VibeOtaManager
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * MiniFile Android signed ECDSA P-256 passive Web OTA configuration and singleton runtime,
 * aligned with `packages/host-android/ota-config.json` and `packages/platform/src/ota-pubkey.ts`.
 */
object MiniFileOtaRuntime {
    const val APP_ID = "com.minifile.explorer"
    const val NATIVE_BRIDGE_VERSION = 1
    const val MANIFEST_URL =
        "https://github.com/codescv/minifile/releases/download/ota-latest/ota-manifest.json"
    const val PUBLIC_KEY_SPKI_BASE64 =
        "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEYu1wiEZPbNe+dub+DxAuBG1myCLOPOj8F17Chg7hDaKtn5ec7tWNAsyNBVC7H119/+j9dDI1BRRWYfGTMyUXfQ=="

    val ALLOWED_BUNDLE_HOSTS: List<String> = listOf(
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    )

    private val lock = Any()
    private val syncExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "minifile-ota-sync").apply { isDaemon = true }
    }

    @Volatile
    private var manager: VibeOtaManager? = null
    private var launchPrepared = false
    private var readyCallback: Runnable? = null

    fun resolveBundledVersion(context: Context): String {
        return runCatching {
            val pi = context.packageManager.getPackageInfo(context.packageName, 0)
            pi.versionName?.trim()?.removeSuffix("-DEBUG")?.takeIf { it.isNotEmpty() }
        }.getOrNull() ?: "2.0.0"
    }

    fun getManager(context: Context): VibeOtaManager {
        synchronized(lock) {
            manager?.let { return it }
            val appCtx = context.applicationContext
            val otaRoot = File(appCtx.filesDir, MiniFileFileAccessGuard.VIBE_OTA_DIR_NAME)
            val cfg = VibeOtaConfig(
                APP_ID,
                resolveBundledVersion(appCtx),
                NATIVE_BRIDGE_VERSION,
                MANIFEST_URL,
                PUBLIC_KEY_SPKI_BASE64,
                ALLOWED_BUNDLE_HOSTS,
                otaRoot,
            )
            return VibeOtaManager(
                cfg,
                VibeOtaHttp.UrlConnectionClient(),
            ) { msg -> Diag.breadcrumb(Diag.APP, "OTA: $msg") }.also { manager = it }
        }
    }

    fun prepareLaunchOnce(context: Context): VibeOtaManager.LaunchDecision {
        synchronized(lock) {
            val mgr = getManager(context)
            if (!launchPrepared) {
                clearCapacitorPersistedServerPath(context)
                val decision = mgr.prepareLaunch()
                launchPrepared = true
                return decision
            }
            return mgr.currentLaunchDecision()
        }
    }

    fun triggerPassiveSyncOnce(context: Context): Boolean {
        val appCtx = context.applicationContext
        val mgr = getManager(appCtx)
        if (!mgr.tryClaimPassiveSyncWindow(System.currentTimeMillis(), VibeOtaManager.PASSIVE_SYNC_THROTTLE_MS)) {
            return false
        }
        syncExecutor.execute {
            runCatching { mgr.sync() }
        }
        return true
    }

    fun setOnAppReadyCallback(callback: Runnable?) {
        synchronized(lock) {
            readyCallback = callback
        }
    }

    fun clearOnAppReadyCallback(expected: Runnable?) {
        synchronized(lock) {
            if (expected != null && readyCallback === expected) {
                readyCallback = null
            }
        }
    }

    fun notifyAppReady(context: Context): VibeOtaManager.Status {
        val cb: Runnable?
        val status: VibeOtaManager.Status
        synchronized(lock) {
            status = getManager(context).notifyAppReady()
            cb = readyCallback
            readyCallback = null
        }
        cb?.run()
        return status
    }

    fun rollbackUnconfirmedLaunch(context: Context, reason: String): VibeOtaManager.RollbackResult {
        synchronized(lock) {
            val result = getManager(context).rollbackUnconfirmedLaunch(reason)
            if (!result.needsConfirmation) {
                readyCallback = null
            }
            return result
        }
    }

    fun resetToBundled(context: Context) {
        val cb: Runnable?
        synchronized(lock) {
            getManager(context).resetToBundled()
            cb = readyCallback
            readyCallback = null
        }
        cb?.run()
    }

    private fun clearCapacitorPersistedServerPath(context: Context) {
        val prefs = context.applicationContext
            .getSharedPreferences(WebView.WEBVIEW_PREFS_NAME, Activity.MODE_PRIVATE)
        if (prefs.contains(WebView.CAP_SERVER_PATH)) {
            prefs.edit().remove(WebView.CAP_SERVER_PATH).apply()
        }
    }
}
