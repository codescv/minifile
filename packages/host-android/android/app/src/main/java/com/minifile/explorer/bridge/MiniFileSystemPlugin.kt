package com.minifile.explorer.bridge

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ResolveInfo
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import android.provider.Settings
import androidx.activity.result.ActivityResult
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import com.getcapacitor.JSObject
import com.getcapacitor.Plugin
import com.getcapacitor.PluginCall
import com.getcapacitor.PluginMethod
import com.getcapacitor.annotation.ActivityCallback
import com.getcapacitor.annotation.CapacitorPlugin
import com.minifile.explorer.BuildConfig
import com.minifile.explorer.MainActivity
import com.minifile.explorer.MiniFileApplication
import com.minifile.explorer.core.diag.DiagnosticLogRedactor
import com.minifile.explorer.core.feedback.AgentFeedbackBuilder
import com.minifile.explorer.core.feedback.BuiltAgentFeedback
import com.minifile.explorer.core.feedback.FeedbackEmailTargetResolver
import com.minifile.explorer.core.feedback.FeedbackMetadata
import com.minifile.explorer.core.feedback.FeedbackSendIntentSpec
import com.minifile.explorer.core.feedback.ResolvedEmailActivity
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.data.AndroidVolumeProvider
import com.minifile.explorer.data.update.InstallLaunchResult
import com.minifile.explorer.di.AppContainer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.File
import java.io.IOException

/**
 * Plugin 4: `MiniFileSystem` — capabilities, unified settings, Android 12+ Material You dynamic
 * palette, navigation state persistence, storage/media permissions, diagnostics, Android Agent
 * Feedback email flow, and manual GitHub APK updater.
 */
@CapacitorPlugin(name = "MiniFileSystem")
class MiniFileSystemPlugin : Plugin() {

    companion object {
        const val MINIFILE_SIGNING_SHA1 =
            "F5:D0:CC:CF:DA:49:44:0B:BB:54:22:CB:88:0F:C8:C6:81:66:A6:54"
        private const val KEY_NAV_STATE = "v2_persisted_nav_state"
        private const val MAX_FEEDBACK_ATTACHMENT_BYTES = 15L * 1024L * 1024L
        private const val STALE_FEEDBACK_FILE_AGE_MS = 24L * 3600L * 1000L
    }

    private val pluginScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val container: AppContainer
        get() = (context.applicationContext as MiniFileApplication).container

    override fun load() {
        super.load()
        val c = container

        pluginScope.launch {
            c.settingsRepository.settings.collectLatest { settings ->
                val payload = JSObject().apply {
                    put("settings", BridgeJson.toJSObject(BridgeJson.unifiedSettings(settings)))
                }
                notifyListeners("settingsChanged", payload)
            }
        }
        pluginScope.launch {
            c.dynamicPaletteEvents.collect { palette ->
                notifyListeners("dynamicPaletteChanged", BridgeJson.toJSObject(BridgeJson.dynamicPaletteResponse(palette)))
            }
        }
        pluginScope.launch {
            c.storagePermissionEvents.collect { (allFiles, mediaLoc) ->
                notifyListeners(
                    "storagePermissionChanged",
                    JSObject().apply {
                        put("hasAllFilesAccess", allFiles)
                        put("hasMediaLocation", mediaLoc)
                    },
                )
            }
        }
        pluginScope.launch {
            c.diagnostics.stats.collectLatest { stats ->
                notifyListeners(
                    "diagnosticStatsChanged",
                    JSObject().apply {
                        put("enabled", c.diagnostics.logger.enabled)
                        put("totalBytes", stats.totalBytes)
                    },
                )
            }
        }
        pluginScope.launch {
            c.updateManager.state.collectLatest { state ->
                notifyListeners(
                    "apkUpdateStateChanged",
                    JSObject().apply {
                        put("state", BridgeJson.toJSObject(BridgeJson.apkUpdateState(state)))
                    },
                )
            }
        }
        pluginScope.launch {
            c.updateManager.silentAvailablePrompt.collect { release ->
                notifyListeners(
                    "silentApkUpdateAvailable",
                    JSObject().apply { put("tagName", release.tagName) },
                )
            }
        }
        pluginScope.launch {
            c.openTabEvents.collect { pending ->
                notifyListeners(
                    "openTabIntent",
                    JSObject().apply {
                        pending.openTab?.let { put("openTab", it) }
                        pending.openOverlay?.let { put("openOverlay", it) }
                    },
                )
            }
        }
        pluginScope.launch {
            c.toastEvents.collect { toast ->
                notifyListeners(
                    "toastMessage",
                    JSObject().apply {
                        put("message", toast.message)
                        toast.actionLabel?.let { put("actionLabel", it) }
                        toast.actionPath?.let { put("actionPath", it) }
                    },
                )
            }
        }
    }

    override fun handleOnDestroy() {
        pluginScope.cancel()
        super.handleOnDestroy()
    }

    @PluginMethod
    fun getCapabilities(call: PluginCall) {
        pluginScope.launch {
            val cleanVersion = BuildConfig.VERSION_NAME.removeSuffix("-DEBUG")
            val obj = BridgeJson.platformCapabilitiesAndroid(
                appVersion = cleanVersion,
                buildNumber = BuildConfig.VERSION_CODE,
                hasDynamicColor = DynamicPaletteResolver.isSupported(),
                signingSha1 = MINIFILE_SIGNING_SHA1,
                packageName = context.packageName,
                useNativeVideoPlayer = false,
            )
            call.resolve(BridgeJson.toJSObject(obj))
        }
    }

    @PluginMethod
    fun getSettings(call: PluginCall) {
        pluginScope.launch {
            val settings = container.settingsRepository.settings.value
            val ret = JSObject().apply {
                put("settings", BridgeJson.toJSObject(BridgeJson.unifiedSettings(settings)))
            }
            call.resolve(ret)
        }
    }

    @PluginMethod
    fun updateSettings(call: PluginCall) {
        pluginScope.launch {
            try {
                val patchObj = call.getObject("patch")
                val ftpPassword = if (call.data.has("ftpPassword") && !call.data.isNull("ftpPassword")) {
                    call.getString("ftpPassword")
                } else {
                    null
                }
                val prevDiag = container.settingsRepository.settings.value.diagnosticLoggingEnabled
                container.settingsRepository.update { cur ->
                    BridgeJson.applySettingsPatch(cur, patchObj, ftpPassword)
                }
                val updated = container.settingsRepository.settings.value
                if (updated.diagnosticLoggingEnabled != prevDiag) {
                    container.diagnostics.setEnabled(updated.diagnosticLoggingEnabled)
                }
                val ret = JSObject().apply {
                    put("settings", BridgeJson.toJSObject(BridgeJson.unifiedSettings(updated)))
                }
                call.resolve(ret)
            } catch (e: Exception) {
                call.reject(e.message ?: "Failed to update settings", "INTERNAL_ERROR", e)
            }
        }
    }

    @PluginMethod
    fun getDynamicPalette(call: PluginCall) {
        pluginScope.launch {
            val palette = DynamicPaletteResolver.resolve(context)
            call.resolve(BridgeJson.toJSObject(BridgeJson.dynamicPaletteResponse(palette)))
        }
    }

    @PluginMethod
    fun revealLocalFtpPassword(call: PluginCall) {
        pluginScope.launch {
            val pw = container.settingsRepository.settings.value.ftpPassword
            call.resolve(JSObject().apply { put("password", pw) })
        }
    }

    @PluginMethod
    fun saveNavigationState(call: PluginCall) {
        pluginScope.launch {
            val stateObj = call.getObject("state")
            if (stateObj == null) {
                call.reject("Missing state object", "INVALID_ARGUMENT")
                return@launch
            }
            container.keyValueStore.putString(KEY_NAV_STATE, stateObj.toString())
            call.resolve()
        }
    }

    @PluginMethod
    fun restoreNavigationState(call: PluginCall) {
        pluginScope.launch {
            val raw = container.keyValueStore.getString(KEY_NAV_STATE, null)
            val parsedState = raw?.let { runCatching { JSObject(it) }.getOrNull() }
            val pending = container.pendingTabIntent
            container.pendingTabIntent = null

            val ret = JSObject().apply {
                put("state", parsedState ?: JSObject.NULL)
                pending?.openTab?.let { put("openTab", it) }
                pending?.openOverlay?.let { put("openOverlay", it) }
            }
            call.resolve(ret)
        }
    }

    @PluginMethod
    fun getStoragePermissionState(call: PluginCall) {
        pluginScope.launch {
            val hasAllFiles = AndroidVolumeProvider.hasAllFilesAccess(context)
            val hasMediaLoc = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_MEDIA_LOCATION) ==
                    PackageManager.PERMISSION_GRANTED
            } else {
                true
            }
            call.resolve(
                JSObject().apply {
                    put("hasAllFilesAccess", hasAllFiles)
                    put("hasMediaLocation", hasMediaLoc)
                },
            )
        }
    }

    @PluginMethod
    fun requestAllFilesAccess(call: PluginCall) {
        if (AndroidVolumeProvider.hasAllFilesAccess(context)) {
            call.resolve(JSObject().apply { put("granted", true) })
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val intent = Intent(
                Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                Uri.parse("package:${context.packageName}"),
            )
            try {
                startActivityForResult(call, intent, "onAllFilesAccessResult")
            } catch (_: Exception) {
                val fallback = Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)
                runCatching { startActivityForResult(call, fallback, "onAllFilesAccessResult") }
                    .onFailure { call.reject("Unable to open storage settings", "UNAVAILABLE", it as? Exception) }
            }
        } else {
            val act = activity as? MainActivity
            if (act == null) {
                call.reject("Activity unavailable", "UNAVAILABLE")
                return
            }
            act.requestRuntimePermissions(
                arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.WRITE_EXTERNAL_STORAGE),
            ) {
                val granted = AndroidVolumeProvider.hasAllFilesAccess(context)
                pluginScope.launch { container.volumeProvider.refresh() }
                call.resolve(JSObject().apply { put("granted", granted) })
            }
        }
    }

    @ActivityCallback
    private fun onAllFilesAccessResult(call: PluginCall?, @Suppress("UNUSED_PARAMETER") result: ActivityResult?) {
        if (call == null) return
        val granted = AndroidVolumeProvider.hasAllFilesAccess(context)
        pluginScope.launch { container.volumeProvider.refresh() }
        call.resolve(JSObject().apply { put("granted", granted) })
    }

    @PluginMethod
    fun requestMediaLocationPermission(call: PluginCall) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            call.resolve(JSObject().apply { put("granted", true) })
            return
        }
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_MEDIA_LOCATION) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            call.resolve(JSObject().apply { put("granted", true) })
            return
        }
        val act = activity as? MainActivity
        if (act == null) {
            call.reject("Activity unavailable", "UNAVAILABLE")
            return
        }
        act.requestRuntimePermissions(arrayOf(Manifest.permission.ACCESS_MEDIA_LOCATION)) { res ->
            val granted = res[Manifest.permission.ACCESS_MEDIA_LOCATION] == true
            container.galleryController.onAccessMediaLocationResult(granted)
            call.resolve(JSObject().apply { put("granted", granted) })
        }
    }

    @PluginMethod
    fun copyToClipboard(call: PluginCall) {
        val text = call.getString("text")
        if (text == null) {
            call.reject("Missing text", "INVALID_ARGUMENT")
            return
        }
        val label = call.getString("label") ?: "Files"
        bridge.executeOnMainThread {
            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            cm?.setPrimaryClip(ClipData.newPlainText(label, text))
            call.resolve()
        }
    }

    @PluginMethod
    fun openExternalUrl(call: PluginCall) {
        val rawUrl = call.getString("url")?.trim().orEmpty()
        val parsed = runCatching { Uri.parse(rawUrl) }.getOrNull()
        val scheme = parsed?.scheme?.lowercase()
        if (parsed == null || (scheme != "https" && scheme != "http")) {
            call.reject("Only http/https URLs are permitted", "INVALID_ARGUMENT")
            return
        }
        try {
            val intent = Intent(Intent.ACTION_VIEW, parsed).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(intent)
            call.resolve()
        } catch (e: Exception) {
            call.reject(e.message ?: "Unable to open URL", "UNAVAILABLE", e)
        }
    }

    @PluginMethod
    fun setKeepScreenOn(call: PluginCall) {
        val enabled = call.getBoolean("enabled") ?: false
        (activity as? MainActivity)?.setKeepScreenOnFlag(enabled)
        call.resolve()
    }

    @PluginMethod
    fun setSystemBarTheme(call: PluginCall) {
        val dark = call.getBoolean("dark") ?: true
        (activity as? MainActivity)?.setSystemBarAppearance(dark)
        call.resolve()
    }

    // --- Diagnostics ---

    @PluginMethod
    fun getDiagnosticStats(call: PluginCall) {
        pluginScope.launch {
            val stats = container.diagnostics.stats.value
            call.resolve(
                JSObject().apply {
                    put("enabled", container.diagnostics.logger.enabled)
                    put("totalBytes", stats.totalBytes)
                },
            )
        }
    }

    @PluginMethod
    fun copyDiagnosticLogs(call: PluginCall) {
        pluginScope.launch {
            try {
                val text = container.diagnostics.clipboardText()
                bridge.executeOnMainThread {
                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                    cm?.setPrimaryClip(ClipData.newPlainText("MiniFile Diagnostics", text))
                    call.resolve(JSObject().apply { put("ok", true) })
                }
            } catch (e: Exception) {
                call.reject(e.message ?: "Failed to copy diagnostic logs", "INTERNAL_ERROR", e)
            }
        }
    }

    @PluginMethod
    fun exportDiagnosticLogs(call: PluginCall) {
        pluginScope.launch {
            try {
                val file = container.diagnostics.writeExportFile()
                val intent = container.diagnostics.shareIntent(file).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                context.startActivity(intent)
                call.resolve(JSObject().apply { put("ok", true) })
            } catch (e: Exception) {
                call.reject(e.message ?: "Failed to export diagnostic logs", "INTERNAL_ERROR", e)
            }
        }
    }

    @PluginMethod
    fun clearDiagnosticLogs(call: PluginCall) {
        pluginScope.launch {
            try {
                container.diagnostics.clear()
                call.resolve()
            } catch (e: Exception) {
                call.reject(e.message ?: "Failed to clear diagnostic logs", "INTERNAL_ERROR", e)
            }
        }
    }

    // --- Feedback ---

    @PluginMethod
    fun presentNativeFeedbackSheet(call: PluginCall) {
        call.reject("Native feedback sheet is iOS-only", "UNIMPLEMENTED")
    }

    @PluginMethod
    fun pickFeedbackImage(call: PluginCall) {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "image/*"
        }
        runCatching { startActivityForResult(call, intent, "onPickFeedbackImageResult") }
            .onFailure { call.reject(it.message ?: "Image picker unavailable", "UNAVAILABLE", it as? Exception) }
    }

    @ActivityCallback
    private fun onPickFeedbackImageResult(call: PluginCall?, result: ActivityResult?) {
        if (call == null) return
        val uri = if (result?.resultCode == Activity.RESULT_OK) result.data?.data else null
        if (uri == null) {
            call.resolve(JSObject())
            return
        }
        pluginScope.launch {
            var name = "screenshot.png"
            var sizeBytes = 0L
            runCatching {
                context.contentResolver.query(
                    uri,
                    arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
                    null,
                    null,
                    null,
                )?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (nameIdx >= 0 && !cursor.isNull(nameIdx)) name = cursor.getString(nameIdx)
                        val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                        if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) sizeBytes = cursor.getLong(sizeIdx)
                    }
                }
            }
            call.resolve(
                JSObject().apply {
                    put("uri", uri.toString())
                    put("name", name)
                    put("sizeBytes", sizeBytes)
                },
            )
        }
    }

    @PluginMethod
    fun sendAndroidFeedbackEmail(call: PluginCall) {
        pluginScope.launch {
            try {
                val to = AgentFeedbackBuilder.normalizeEmail(call.getString("to"))
                if (!AgentFeedbackBuilder.isValidEmail(to)) {
                    call.reject("Invalid feedback email address", "INVALID_ARGUMENT")
                    return@launch
                }
                val title = call.getString("title").orEmpty()
                val description = call.getString("description").orEmpty()
                val imageUriStr = call.getString("imageUri")?.takeIf { it.isNotBlank() }
                val includeLogs = call.getBoolean("includeRecentLogs") ?: true

                container.settingsRepository.setAgentFeedbackEmail(to)
                val s = AppI18n.current()
                val stagedScreenshot = imageUriStr?.let { raw ->
                    stageScreenshotForShare(context, Uri.parse(raw))
                }
                val metadata = FeedbackMetadata(
                    appName = "Files",
                    packageName = context.packageName,
                    versionName = BuildConfig.VERSION_NAME,
                    versionCode = BuildConfig.VERSION_CODE,
                    deviceManufacturer = Build.MANUFACTURER.orEmpty(),
                    deviceModel = Build.MODEL.orEmpty(),
                    androidRelease = Build.VERSION.RELEASE.orEmpty(),
                    sdkInt = Build.VERSION.SDK_INT,
                )
                val redactedTitle = DiagnosticLogRedactor.redact(title)
                val redactedDesc = DiagnosticLogRedactor.redact(description)
                val built = AgentFeedbackBuilder.build(
                    recipientEmail = to,
                    feedbackText = redactedDesc,
                    metadata = metadata,
                    screenshotName = stagedScreenshot?.displayName,
                    title = redactedTitle,
                    strings = s,
                )
                val stagedLog = if (includeLogs) {
                    runCatching {
                        val (logName, logText) = container.diagnostics.buildFeedbackLogText(
                            subject = built.subject,
                            userTitle = redactedTitle,
                            userDescription = redactedDesc,
                        )
                        stageDiagnosticLogForShare(context, logName, logText)
                    }.getOrNull()
                } else {
                    null
                }
                val attachments = listOfNotNull(stagedScreenshot, stagedLog)
                withContext(Dispatchers.Main) {
                    launchFeedbackEmailIntent(context, built, attachments)
                }
                call.resolve()
            } catch (e: Exception) {
                call.reject(e.message ?: "Failed to compose feedback email", "INTERNAL_ERROR", e)
            }
        }
    }

    // --- Android APK Updater ---

    @PluginMethod
    fun getApkUpdateState(call: PluginCall) {
        pluginScope.launch {
            val st = container.updateManager.state.value
            call.resolve(
                JSObject().apply {
                    put("state", BridgeJson.toJSObject(BridgeJson.apkUpdateState(st)))
                },
            )
        }
    }

    @PluginMethod
    fun checkApkUpdate(call: PluginCall) {
        val force = call.getBoolean("force") ?: true
        container.updateManager.check(force = force)
        call.resolve()
    }

    @PluginMethod
    fun downloadAndInstallApk(call: PluginCall) {
        container.updateManager.download(
            onReadyToInstall = {
                launchReadyApkInstaller()
            },
        )
        call.resolve()
    }

    @PluginMethod
    fun installReadyApk(call: PluginCall) {
        val err = launchReadyApkInstaller()
        if (err != null) {
            call.reject(err, "INTERNAL_ERROR")
        } else {
            call.resolve()
        }
    }

    @PluginMethod
    fun cancelApkDownload(call: PluginCall) {
        container.updateManager.cancel()
        call.resolve()
    }

    @PluginMethod
    fun dismissSilentUpdateNotice(call: PluginCall) {
        val tagName = call.getString("tagName")?.trim().orEmpty()
        if (tagName.isNotEmpty()) {
            container.updateManager.dismissSilentNotice(tagName)
        }
        call.resolve()
    }

    private fun launchReadyApkInstaller(): String? {
        val hostCtx = activity ?: context
        return when (val res = container.updateManager.launchInstaller(hostCtx)) {
            InstallLaunchResult.Launched -> null
            is InstallLaunchResult.NeedsUnknownSourcesPermission -> {
                runCatching { hostCtx.startActivity(res.settingsIntent) }
                    .exceptionOrNull()?.message
            }
            is InstallLaunchResult.Failed -> res.message
        }
    }

    // --- Feedback email staging & explicit-target launch helpers ---

    private data class StagedFeedbackFile(
        val shareUri: Uri,
        val displayName: String,
        val mimeType: String,
    )

    private fun sanitizeAttachmentFileName(raw: String): String {
        val cleaned = raw
            .replace('/', '_')
            .replace('\\', '_')
            .replace(Regex("""[\u0000-\u001F\u007F]"""), "")
            .trim()
            .trimStart('.')
        if (cleaned.isEmpty()) return "screenshot.png"
        return if (cleaned.contains('.')) cleaned.take(96) else "${cleaned.take(88)}.png"
    }

    private fun purgeStaleFeedbackFiles(dir: File) {
        val now = System.currentTimeMillis()
        dir.listFiles()?.forEach { existing ->
            if (existing.isFile && now - existing.lastModified() > STALE_FEEDBACK_FILE_AGE_MS) {
                runCatching { existing.delete() }
            }
        }
    }

    private fun stageScreenshotForShare(context: Context, sourceUri: Uri): StagedFeedbackFile {
        val dir = File(context.cacheDir, "feedback").apply { mkdirs() }
        purgeStaleFeedbackFiles(dir)
        val queried = runCatching {
            context.contentResolver.query(sourceUri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0 && c.moveToFirst()) c.getString(idx) else null
            }
        }.getOrNull()
        val safeName = sanitizeAttachmentFileName(queried ?: sourceUri.lastPathSegment?.substringAfterLast('/') ?: "screenshot.png")
        val target = File(dir, "fb_${System.currentTimeMillis()}_$safeName")
        val mimeType = context.contentResolver.getType(sourceUri)
            ?.takeIf { it.startsWith("image/", ignoreCase = true) }
            ?: "image/jpeg"

        val input = context.contentResolver.openInputStream(sourceUri)
            ?: throw IOException(AppI18n.current()[Str.AGENT_FEEDBACK_READ_IMAGE_FAILED])
        input.use { ins ->
            target.outputStream().use { outs ->
                val buf = ByteArray(64 * 1024)
                var total = 0L
                while (true) {
                    val n = ins.read(buf)
                    if (n < 0) break
                    if (n == 0) continue
                    total += n
                    if (total > MAX_FEEDBACK_ATTACHMENT_BYTES) {
                        outs.close()
                        target.delete()
                        throw IOException(AppI18n.current()[Str.AGENT_FEEDBACK_IMAGE_TOO_LARGE])
                    }
                    outs.write(buf, 0, n)
                }
                outs.flush()
            }
        }
        val shareUri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", target)
        return StagedFeedbackFile(shareUri, safeName, mimeType)
    }

    private fun stageDiagnosticLogForShare(context: Context, fileName: String, content: String): StagedFeedbackFile {
        val dir = File(context.cacheDir, "feedback").apply { mkdirs() }
        purgeStaleFeedbackFiles(dir)
        val safeName = sanitizeAttachmentFileName(fileName)
        val target = File(dir, safeName)
        target.writeText(content, Charsets.UTF_8)
        val shareUri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", target)
        return StagedFeedbackFile(shareUri, safeName, FeedbackEmailTargetResolver.TEXT_PLAIN_MIME)
    }

    private fun launchFeedbackEmailIntent(
        context: Context,
        built: BuiltAgentFeedback,
        stagedAttachments: List<StagedFeedbackFile>,
    ) {
        val pm = context.packageManager
        val mailtoProbes = listOf(
            Intent(Intent.ACTION_SENDTO, Uri.parse(built.mailtoUri)),
            Intent(Intent.ACTION_SENDTO, Uri.parse("mailto:")),
        )
        val defaultMailto = mailtoProbes.firstNotNullOfOrNull { probe ->
            runCatching { pm.resolveDefaultEmailActivity(probe) }.getOrNull()
        }
        val mailtoActivities = mailtoProbes
            .flatMap { probe ->
                pm.queryEmailActivitiesSafe(probe, PackageManager.MATCH_DEFAULT_ONLY) +
                    pm.queryEmailActivitiesSafe(probe, 0)
            }
            .distinct()

        if (stagedAttachments.isEmpty()) {
            fun buildSendTo(pkg: String?): Intent = Intent(Intent.ACTION_SENDTO).apply {
                data = Uri.parse(built.mailtoUri)
                if (pkg != null) setPackage(pkg)
                putExtra(Intent.EXTRA_EMAIL, arrayOf(built.recipientEmail))
                putExtra(Intent.EXTRA_SUBJECT, built.subject)
                putExtra(Intent.EXTRA_TEXT, built.body)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            if (context.tryStartActivity(buildSendTo(null))) return
            val emailPackages = FeedbackEmailTargetResolver.orderEmailPackages(defaultMailto, mailtoActivities, false)
            for (pkg in emailPackages) {
                if (context.tryStartActivity(buildSendTo(pkg))) return
            }
            val fallback = Intent(Intent.ACTION_SEND).apply {
                type = FeedbackEmailTargetResolver.RFC822_MIME
                putExtra(Intent.EXTRA_EMAIL, arrayOf(built.recipientEmail))
                putExtra(Intent.EXTRA_SUBJECT, built.subject)
                putExtra(Intent.EXTRA_TEXT, built.body)
            }
            context.startActivity(
                Intent.createChooser(fallback, AppI18n.current()[Str.AGENT_FEEDBACK_CHOOSER_TITLE])
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            return
        }

        val attachmentUris = stagedAttachments.map { it.shareUri }
        val attachmentMimes = stagedAttachments.map { it.mimeType }
        val targets = FeedbackEmailTargetResolver.resolveComposeTargets(
            defaultMailto = defaultMailto,
            mailtoActivities = mailtoActivities,
            attachmentMimes = attachmentMimes,
        ) { pkg, action, mime ->
            val probe = Intent(action).apply {
                type = mime
                setPackage(pkg)
            }
            pm.queryEmailActivitiesSafe(probe, PackageManager.MATCH_DEFAULT_ONLY)
                .ifEmpty { pm.queryEmailActivitiesSafe(probe, 0) }
        }

        for (target in targets) {
            val spec = FeedbackEmailTargetResolver.buildAttachmentSendSpec(
                payload = built,
                target = target,
                attachmentUris = attachmentUris.map { it.toString() },
            )
            for (attachmentUri in attachmentUris) {
                runCatching {
                    context.grantUriPermission(target.packageName, attachmentUri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
            }
            if (context.tryStartActivity(spec.toIntent(attachmentUris).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))) {
                return
            }
        }

        val isMultiple = attachmentUris.size >= 2
        val fallbackSend = Intent(if (isMultiple) Intent.ACTION_SEND_MULTIPLE else Intent.ACTION_SEND).apply {
            type = if (isMultiple) {
                FeedbackEmailTargetResolver.commonMimeType(attachmentMimes)
            } else {
                attachmentMimes.first().ifBlank { FeedbackEmailTargetResolver.WILDCARD_MIME }
            }
            putExtra(Intent.EXTRA_EMAIL, arrayOf(built.recipientEmail))
            putExtra(Intent.EXTRA_SUBJECT, built.subject)
            putExtra(Intent.EXTRA_TEXT, built.body)
            if (isMultiple) {
                putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(attachmentUris))
                clipData = buildFeedbackClipData(FeedbackEmailTargetResolver.CLIP_LABEL_MULTIPLE, attachmentUris)
            } else {
                putExtra(Intent.EXTRA_STREAM, attachmentUris.first())
                clipData = ClipData.newRawUri(FeedbackEmailTargetResolver.CLIP_LABEL, attachmentUris.first())
            }
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        context.startActivity(
            Intent.createChooser(fallbackSend, AppI18n.current()[Str.AGENT_FEEDBACK_CHOOSER_TITLE])
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK),
        )
    }

    private fun FeedbackSendIntentSpec.toIntent(streamUris: List<Uri>): Intent {
        val intent = Intent(action)
        if (className != null) {
            intent.component = ComponentName(packageName, className)
        } else {
            intent.setPackage(packageName)
        }
        intent.type = mimeType
        intent.putExtra(Intent.EXTRA_EMAIL, recipients.toTypedArray())
        intent.putExtra(Intent.EXTRA_SUBJECT, subject)
        intent.putExtra(Intent.EXTRA_TEXT, text)
        if (streamUris.size >= 2) {
            intent.putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(streamUris))
            intent.clipData = buildFeedbackClipData(clipLabel, streamUris)
        } else if (streamUris.size == 1) {
            intent.putExtra(Intent.EXTRA_STREAM, streamUris.first())
            intent.clipData = ClipData.newRawUri(clipLabel, streamUris.first())
        }
        if (grantReadUriPermission) intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        return intent
    }

    private fun buildFeedbackClipData(label: String, uris: List<Uri>): ClipData {
        val clip = ClipData.newRawUri(label, uris.first())
        for (i in 1 until uris.size) clip.addItem(ClipData.Item(uris[i]))
        return clip
    }

    private fun Context.tryStartActivity(intent: Intent): Boolean =
        try {
            startActivity(intent)
            true
        } catch (_: ActivityNotFoundException) {
            false
        } catch (_: SecurityException) {
            false
        }

    private fun PackageManager.resolveDefaultEmailActivity(intent: Intent): ResolvedEmailActivity? {
        val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            resolveActivity(intent, PackageManager.ResolveInfoFlags.of(PackageManager.MATCH_DEFAULT_ONLY.toLong()))
        } else {
            @Suppress("DEPRECATION")
            resolveActivity(intent, PackageManager.MATCH_DEFAULT_ONLY)
        }
        return info?.toResolvedEmailActivity()
    }

    private fun PackageManager.queryEmailActivitiesSafe(intent: Intent, flags: Int): List<ResolvedEmailActivity> =
        runCatching {
            val infos = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                queryIntentActivities(intent, PackageManager.ResolveInfoFlags.of(flags.toLong()))
            } else {
                @Suppress("DEPRECATION")
                queryIntentActivities(intent, flags)
            }
            infos.mapNotNull { it.toResolvedEmailActivity() }
        }.getOrDefault(emptyList())

    private fun ResolveInfo.toResolvedEmailActivity(): ResolvedEmailActivity? {
        val ai = activityInfo ?: return null
        val pkg = ai.packageName ?: return null
        val name = ai.name ?: return null
        return ResolvedEmailActivity(packageName = pkg, activityName = name)
    }
}
