package com.minifile.explorer.bridge

import com.getcapacitor.JSObject
import com.getcapacitor.Plugin
import com.getcapacitor.PluginCall
import com.getcapacitor.PluginMethod
import com.getcapacitor.annotation.CapacitorPlugin
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/**
 * Plugin 5: `MiniFileOta` — Passive-only ECDSA P-256 signed Web OTA plugin.
 *
 * Strictly exposes only `getStatus`, `confirmBootHealthy`, `applyPendingUpdate`,
 * and `resetToBundled` (no manual check method per contract §2.8).
 */
@CapacitorPlugin(name = "MiniFileOta")
class MiniFileOtaPlugin : Plugin() {
    private val ioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    @PluginMethod
    fun getStatus(call: PluginCall) {
        ioScope.launch {
            try {
                val status = MiniFileOtaRuntime.getManager(context).getStatus()
                val state = when {
                    status.pendingVersion != null -> "pending-restart"
                    status.isOtaActive -> "active-ota"
                    else -> "bundled"
                }
                val ret = JSObject().apply {
                    put("bundledVersion", status.bundledVersion)
                    put("activeWebVersion", status.activeVersion)
                    put("pendingWebVersion", status.pendingVersion ?: JSObject.NULL)
                    put("nativeBridgeVersion", status.nativeBridgeVersion)
                    put("state", state)
                    put("lastError", JSObject.NULL)
                }
                call.resolve(ret)
            } catch (e: Exception) {
                call.reject("getStatus failed: ${e.message}", "INTERNAL_ERROR", e)
            }
        }
    }

    @PluginMethod
    fun confirmBootHealthy(call: PluginCall) {
        ioScope.launch {
            try {
                MiniFileOtaRuntime.notifyAppReady(context)
                call.resolve()
            } catch (e: Exception) {
                call.reject("confirmBootHealthy failed: ${e.message}", "INTERNAL_ERROR", e)
            }
        }
    }

    @PluginMethod
    fun applyPendingUpdate(call: PluginCall) {
        ioScope.launch {
            try {
                val status = MiniFileOtaRuntime.getManager(context).getStatus()
                val hasPending = status.pendingVersion != null
                val ret = JSObject().apply {
                    put("applied", false)
                    put("pendingOnNextLaunch", hasPending)
                }
                call.resolve(ret)
            } catch (e: Exception) {
                call.reject("applyPendingUpdate failed: ${e.message}", "INTERNAL_ERROR", e)
            }
        }
    }

    @PluginMethod
    fun resetToBundled(call: PluginCall) {
        ioScope.launch {
            try {
                MiniFileOtaRuntime.resetToBundled(context)
                call.resolve()
            } catch (e: Exception) {
                call.reject("resetToBundled failed: ${e.message}", "INTERNAL_ERROR", e)
            }
        }
    }
}
