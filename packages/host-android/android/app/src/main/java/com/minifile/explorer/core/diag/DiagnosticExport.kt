package com.minifile.explorer.core.diag

import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.AppStrings
import com.minifile.explorer.core.i18n.ResolvedLanguage
import com.minifile.explorer.core.i18n.Str
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

/** Snapshot of app/device/network context recorded in the `[SESSION]` banner and export header. */
data class DiagnosticEnvironment(
    val appVersion: String,
    val versionCode: Long,
    val platform: String,
    val device: String,
    /** e.g. `wlan0 192.168.1.23/24`, `ap0 192.168.49.1/24 (hotspot)`. */
    val interfaces: List<String>,
    val discoverable: Boolean,
    val httpServer: String,
    val ftpServer: String,
    val extra: List<Pair<String, String>> = emptyList(),
)

object DiagnosticExport {
    /** UTF-16 chars: ≈256 KB in a Binder parcel, far below the 1 MB transaction buffer. */
    const val CLIPBOARD_MAX_CHARS = 128 * 1024
    const val FEEDBACK_MAX_BYTES = 192 * 1024
    const val FEEDBACK_CRASH_MAX_BYTES = 32 * 1024
    const val FEEDBACK_APP_LOG_MAX_BYTES = 112 * 1024
    const val FEEDBACK_SYSTEM_LOG_MAX_BYTES = 64 * 1024
    const val PROJECT_ALIAS = "minifile"
    const val FILE_PREFIX = "minifile-android-diag-"
    const val EXPORT_DIR = "diag_export"

    private val FILE_STAMP: DateTimeFormatter = DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss")

    fun exportFileName(epochMs: Long, zone: ZoneId): String =
        FILE_PREFIX + FILE_STAMP.format(Instant.ofEpochMilli(epochMs).atZone(zone)) + ".txt"

    /** Settings ▸ Diagnostics row caption. */
    fun statusLine(
        enabled: Boolean,
        totalBytes: Long,
        strings: AppStrings = AppI18n.stringsFor(ResolvedLanguage.EN),
    ): String = when {
        enabled -> strings.format(Str.DIAG_STATUS_RECORDING, formatSize(totalBytes))
        totalBytes > 0L -> strings.format(Str.DIAG_STATUS_OFF_SAVED, formatSize(totalBytes))
        else -> strings[Str.DIAG_STATUS_OFF]
    }

    /** `0 B`, `812 B`, `18.4 KB`, `1.0 MB` (1024-based, always `.` decimal separator). */
    fun formatSize(bytes: Long): String {
        val b = bytes.coerceAtLeast(0L)
        if (b < 1024L) return "$b B"
        val kb = b / 1024.0
        if (kb < 1024.0) return String.format(Locale.US, "%.1f KB", kb)
        return String.format(Locale.US, "%.1f MB", kb / 1024.0)
    }

    fun sessionBanner(env: DiagnosticEnvironment, reason: String = "diagnostic logging enabled"): String = buildString {
        append(reason)
        append(" · app=").append(env.appVersion).append(" (").append(env.versionCode).append(')')
        append(" · os=").append(env.platform)
        append(" · device=").append(env.device)
        append(" · discoverable=").append(if (env.discoverable) "on" else "off")
        append(" · http=").append(env.httpServer)
        append(" · ftp=").append(env.ftpServer)
        append(" · ifaces=[").append(env.interfaces.joinToString(", ")).append(']')
        env.extra.forEach { (k, v) -> append(" · ").append(k).append('=').append(v) }
    }

    fun header(env: DiagnosticEnvironment, generatedAtMs: Long, zone: ZoneId, stats: DiagnosticLogStats): String =
        buildString {
            append("# MiniFile diagnostic log\n")
            append("# generated: ").append(DiagnosticLogger.formatTimestamp(generatedAtMs, zone)).append('\n')
            append("# app: ").append(env.appVersion).append(" (").append(env.versionCode).append(")\n")
            append("# os: ").append(env.platform).append('\n')
            append("# device: ").append(env.device).append('\n')
            append("# discoverable: ").append(if (env.discoverable) "on" else "off").append('\n')
            append("# http: ").append(env.httpServer).append('\n')
            append("# ftp: ").append(env.ftpServer).append('\n')
            append("# interfaces: ").append(env.interfaces.joinToString(", ").ifEmpty { "none" }).append('\n')
            env.extra.forEach { (k, v) -> append("# ").append(k).append(": ").append(v).append('\n') }
            append("# log bytes: ").append(stats.totalBytes)
            if (stats.droppedLines > 0) append(" (dropped ").append(stats.droppedLines).append(" lines)")
            append('\n')
            append("# ---\n")
        }.let(DiagnosticLogRedactor::redact)

    /**
     * Header + chronological body. When [maxChars] is set and the result would exceed it, the *oldest* lines are
     * dropped (cut at a line boundary) and a `# … truncated …` marker is inserted, so the newest events — the
     * ones being debugged — always survive. The returned string never exceeds [maxChars].
     */
    fun compose(header: String, body: String, maxChars: Int? = null): String {
        val trimmedBody = body.ifEmpty { "# (no diagnostic log lines recorded)\n" }
        val full = header + trimmedBody
        if (maxChars == null || full.length <= maxChars) return full
        val marker = "# \u2026 truncated %d earlier chars \u2026\n"
        // Size the marker with the widest possible number so the final string can only be shorter.
        val budget = maxChars - header.length - marker.format(body.length).length
        if (budget <= 0) return full.take(maxChars)
        val minStart = body.length - budget
        val nl = body.indexOf('\n', (minStart - 1).coerceAtLeast(0))
        var start = if (nl >= 0) nl + 1 else minStart
        if (start < body.length && Character.isLowSurrogate(body[start])) start++
        return header + marker.format(start) + body.substring(start)
    }

    /**
     * Composes the self-contained ≤ 192 KiB UTF-8 Agent Feedback diagnostic log attachment, merging:
     * 1. Header & User Report (`Subject:`, `Project: minifile`, user title/description, env snapshot)
     * 2. `[PREVIOUS CRASH]` (≤ 32 KiB, when present and ≤ 30 min old)
     * 3. `[APP RING BUFFER — last 10m]` (shares 112 KiB app-log budget with optional verbose disk tail)
     * 4. `[VERBOSE DISK LOG TAIL — last 10m]` (included when verbose disk logging is ON or has recent entries)
     * 5. `[SYSTEM LOG — last 10m]` (remaining budget up to 64 KiB)
     */
    fun composeFeedbackLog(
        subject: String,
        userTitle: String,
        userDescription: String,
        env: DiagnosticEnvironment,
        generatedAtMs: Long,
        zone: ZoneId,
        ringStats: RecentDiagRingStats,
        ringLines: List<String>,
        verboseDiskTailLines: List<String> = emptyList(),
        previousCrash: String? = null,
        systemLogLines: List<String> = emptyList(),
        localeTag: String = Locale.getDefault().toLanguageTag(),
        uptimeMs: Long = 0L,
        windowMs: Long = RecentDiagRingBuffer.DEFAULT_WINDOW_MS,
        maxTotalBytes: Int = FEEDBACK_MAX_BYTES,
    ): String {
        val windowLabel = "${(windowMs / 60_000L).coerceAtLeast(1L)}m"
        val headerText = buildFeedbackHeader(
            subject = subject,
            userTitle = userTitle,
            userDescription = userDescription,
            env = env,
            generatedAtMs = generatedAtMs,
            zone = zone,
            ringStats = ringStats,
            localeTag = localeTag,
            uptimeMs = uptimeMs,
            windowLabel = windowLabel,
        )
        val headerBytes = RecentDiagRingBuffer.utf8Size(headerText)
        if (headerBytes >= maxTotalBytes) {
            return RecentDiagRingBuffer.truncatePrefixUtf8(headerText, maxTotalBytes)
        }

        val out = StringBuilder(minOf(maxTotalBytes, 32 * 1024))
        out.append(headerText)
        var remaining = maxTotalBytes - headerBytes

        // 2. [PREVIOUS CRASH] (up to 32 KiB)
        val cleanCrash = previousCrash?.trim()?.takeIf { it.isNotEmpty() }
            ?.let(DiagnosticLogRedactor::redact)
        if (cleanCrash != null && remaining > 64) {
            val sh = "\n[PREVIOUS CRASH]\n"
            val shBytes = RecentDiagRingBuffer.utf8Size(sh)
            val budget = minOf(FEEDBACK_CRASH_MAX_BYTES, remaining - shBytes)
            if (budget > 0) {
                val fitted = ensureTrailingNewline(RecentDiagRingBuffer.truncatePrefixUtf8(cleanCrash, budget))
                val sectionBytes = shBytes + RecentDiagRingBuffer.utf8Size(fitted)
                if (sectionBytes <= remaining) {
                    out.append(sh).append(fitted)
                    remaining -= sectionBytes
                }
            }
        }

        // 3 & 4. App logs share up to 112 KiB budget: always-on ring buffer + optional verbose disk tail.
        val appBudgetTotal = minOf(FEEDBACK_APP_LOG_MAX_BYTES, remaining)
        var appRemaining = appBudgetTotal

        val hasDiskTail = verboseDiskTailLines.isNotEmpty()
        val ringShareCap = if (hasDiskTail) appBudgetTotal / 2 else appBudgetTotal

        val ringHeader = "\n[APP RING BUFFER — last $windowLabel]\n"
        val ringHeaderBytes = RecentDiagRingBuffer.utf8Size(ringHeader)
        if (appRemaining > ringHeaderBytes && remaining > ringHeaderBytes) {
            val rawRing = if (ringLines.isEmpty()) {
                "# (no app breadcrumb entries in the last $windowLabel)\n"
            } else {
                ringLines.joinToString("\n", postfix = "\n") { DiagnosticLogRedactor.redact(it) }
            }
            val diskBytesNeeded = if (hasDiskTail) {
                val diskHeaderLen = RecentDiagRingBuffer.utf8Size("\n[VERBOSE DISK LOG TAIL — last $windowLabel]\n")
                val rawDiskLen = verboseDiskTailLines.sumOf { RecentDiagRingBuffer.utf8Size(it) + 1 }
                diskHeaderLen + rawDiskLen
            } else {
                0
            }
            // Give ring buffer any unused portion of the disk tail share too.
            val ringCap = if (hasDiskTail) {
                maxOf(ringShareCap, appRemaining - diskBytesNeeded)
            } else {
                appRemaining
            }.coerceAtMost(minOf(appRemaining, remaining))

            val bodyBudget = (ringCap - ringHeaderBytes).coerceAtLeast(0)
            if (bodyBudget > 0) {
                val fittedRing = RecentDiagRingBuffer.truncateNewestUtf8(rawRing, bodyBudget)
                val secBytes = ringHeaderBytes + RecentDiagRingBuffer.utf8Size(fittedRing)
                if (secBytes <= remaining) {
                    out.append(ringHeader).append(fittedRing)
                    remaining -= secBytes
                    appRemaining = (appRemaining - secBytes).coerceAtLeast(0)
                }
            }
        }

        if (hasDiskTail) {
            val diskHeader = "\n[VERBOSE DISK LOG TAIL — last $windowLabel]\n"
            val diskHeaderBytes = RecentDiagRingBuffer.utf8Size(diskHeader)
            val diskBudgetTotal = minOf(appRemaining, remaining)
            if (diskBudgetTotal > diskHeaderBytes) {
                val rawDisk = verboseDiskTailLines.joinToString("\n", postfix = "\n") { DiagnosticLogRedactor.redact(it) }
                val fittedDisk = RecentDiagRingBuffer.truncateNewestUtf8(rawDisk, diskBudgetTotal - diskHeaderBytes)
                val secBytes = diskHeaderBytes + RecentDiagRingBuffer.utf8Size(fittedDisk)
                if (secBytes <= remaining) {
                    out.append(diskHeader).append(fittedDisk)
                    remaining -= secBytes
                }
            }
        }

        // 5. [SYSTEM LOG — last 10m] (remaining budget, max 64 KiB)
        val sysHeader = "\n[SYSTEM LOG — last $windowLabel]\n"
        val sysHeaderBytes = RecentDiagRingBuffer.utf8Size(sysHeader)
        if (remaining > sysHeaderBytes) {
            val rawSys = if (systemLogLines.isEmpty()) {
                "# (no system logcat entries captured)\n"
            } else {
                systemLogLines.joinToString("\n", postfix = "\n") { DiagnosticLogRedactor.redact(it) }
            }
            val sysBudget = minOf(FEEDBACK_SYSTEM_LOG_MAX_BYTES, remaining - sysHeaderBytes)
            val fittedSys = RecentDiagRingBuffer.truncateNewestUtf8(rawSys, sysBudget)
            val secBytes = sysHeaderBytes + RecentDiagRingBuffer.utf8Size(fittedSys)
            if (secBytes <= remaining) {
                out.append(sysHeader).append(fittedSys)
            }
        }

        return out.toString()
    }

    private fun buildFeedbackHeader(
        subject: String,
        userTitle: String,
        userDescription: String,
        env: DiagnosticEnvironment,
        generatedAtMs: Long,
        zone: ZoneId,
        ringStats: RecentDiagRingStats,
        localeTag: String,
        uptimeMs: Long,
        windowLabel: String,
    ): String {
        val raw = buildString {
            append("# MiniFile Diagnostic Log\n")
            append("Subject: ").append(subject.replace(Regex("\\s+"), " ").trim()).append('\n')
            append("Project: ").append(PROJECT_ALIAS).append('\n')
            val cleanTitle = userTitle.replace(Regex("\\s+"), " ").trim()
            if (cleanTitle.isNotEmpty()) {
                append("User Title: ").append(cleanTitle).append('\n')
            }
            val cleanDesc = userDescription
                .replace("\r\n", "\n")
                .replace('\r', '\n')
                .trim()
            if (cleanDesc.isNotEmpty()) {
                append("User Description:\n").append(cleanDesc).append('\n')
            }
            append("# generated: ").append(DiagnosticLogger.formatTimestamp(generatedAtMs, zone)).append('\n')
            append("# app: ").append(env.appVersion).append(" (").append(env.versionCode).append(")\n")
            append("# os: ").append(env.platform).append('\n')
            append("# device: ").append(env.device).append('\n')
            if (localeTag.isNotBlank()) {
                append("# locale: ").append(localeTag.trim()).append('\n')
            }
            append("# uptime: ").append(formatUptime(uptimeMs)).append('\n')
            append("# window: ").append(windowLabel).append('\n')
            append("# ring: entries=").append(ringStats.entryCount)
                .append(" dropped=").append(ringStats.droppedCount)
                .append('\n')
            append("# discoverable: ").append(if (env.discoverable) "on" else "off").append('\n')
            append("# http: ").append(env.httpServer).append('\n')
            append("# ftp: ").append(env.ftpServer).append('\n')
            append("# interfaces: ").append(env.interfaces.joinToString(", ").ifEmpty { "none" }).append('\n')
            env.extra.forEach { (k, v) -> append("# ").append(k).append(": ").append(v).append('\n') }
            append("# ---\n")
        }
        return DiagnosticLogRedactor.redact(raw)
    }

    private fun ensureTrailingNewline(text: String): String =
        if (text.isEmpty() || text.endsWith('\n')) text else "$text\n"

    private fun formatUptime(uptimeMs: Long): String {
        val totalSec = (uptimeMs.coerceAtLeast(0L)) / 1000L
        val h = totalSec / 3600L
        val m = (totalSec % 3600L) / 60L
        val s = totalSec % 60L
        return if (h > 0L) "${h}h${m}m${s}s" else "${m}m${s}s"
    }
}
