package com.minifile.explorer.core.diag

import java.io.File
import java.io.PrintWriter
import java.io.StringWriter
import java.time.ZoneId
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Lightweight crash-only persistence (`filesDir/diag/last_crash.txt`).
 *
 * - Strictly 0 disk writes at startup or during normal operation.
 * - On uncaught exception: synchronously writes timestamp, thread name, stack trace, and last 40
 *   ring-buffer entries (redacted via [DiagnosticLogRedactor], capped at ≤ 32 KiB UTF-8) and always
 *   chains to the previous [Thread.UncaughtExceptionHandler].
 * - Included in Feedback log export ONLY when `last_crash.txt` exists and `age <= 30 min`; stale
 *   files older than 24h are deleted lazily on read.
 */
object CrashLogRecorder {
    const val DIAG_DIR_NAME = "diag"
    const val CRASH_FILE_NAME = "last_crash.txt"
    const val MAX_CRASH_BYTES = 32 * 1024
    const val MAX_RECENT_RING_LINES = 40
    const val INCLUSION_MAX_AGE_MS = 30L * 60L * 1000L
    const val STALE_DELETE_AGE_MS = 24L * 60L * 60L * 1000L
    private const val STACK_TRACE_BUDGET_BYTES = 20 * 1024

    private val installed = AtomicBoolean(false)

    fun crashFileIn(filesDir: File): File = File(File(filesDir, DIAG_DIR_NAME), CRASH_FILE_NAME)

    fun install(
        filesDir: File,
        ringBuffer: RecentDiagRingBuffer,
        clock: () -> Long = System::currentTimeMillis,
        zone: () -> ZoneId = ZoneId::systemDefault,
    ): Boolean {
        if (!installed.compareAndSet(false, true)) return false
        val targetFile = crashFileIn(filesDir)
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler(
            createHandler(
                crashFile = targetFile,
                recentLinesProvider = { ringBuffer.snapshotLast(MAX_RECENT_RING_LINES) },
                previousHandler = previous,
                clock = clock,
                zone = zone,
            ),
        )
        return true
    }

    fun createHandler(
        crashFile: File,
        recentLinesProvider: () -> List<String>,
        previousHandler: Thread.UncaughtExceptionHandler?,
        clock: () -> Long = System::currentTimeMillis,
        zone: () -> ZoneId = ZoneId::systemDefault,
    ): Thread.UncaughtExceptionHandler = Thread.UncaughtExceptionHandler { thread, throwable ->
        try {
            recordCrash(
                crashFile = crashFile,
                threadName = thread.name,
                throwable = throwable,
                recentLines = runCatching { recentLinesProvider() }.getOrDefault(emptyList()),
                epochMs = clock(),
                zone = zone(),
            )
        } catch (_: Throwable) {
            // Never suppress crash propagation.
        } finally {
            previousHandler?.uncaughtException(thread, throwable)
        }
    }

    fun formatCrashReport(
        threadName: String,
        throwable: Throwable,
        recentLines: List<String>,
        epochMs: Long = System.currentTimeMillis(),
        zone: ZoneId = ZoneId.systemDefault(),
        maxBytes: Int = MAX_CRASH_BYTES,
    ): String {
        val stackWriter = StringWriter()
        throwable.printStackTrace(PrintWriter(stackWriter))
        val redactedHeader = DiagnosticLogRedactor.redact(
            buildString {
                append("# Crash captured: ").append(DiagnosticLogger.formatTimestamp(epochMs, zone)).append('\n')
                append("# Thread: ").append(threadName.replace(Regex("\\s+"), " ").trim()).append('\n')
                append("# Exception: ").append(throwable.javaClass.name).append('\n')
            },
        )
        val redactedStack = DiagnosticLogRedactor.redact(stackWriter.toString().trimEnd()) + "\n"

        val out = StringBuilder(minOf(maxBytes, 8 * 1024))
        val headerFit = RecentDiagRingBuffer.truncatePrefixUtf8(redactedHeader, maxBytes)
        out.append(headerFit)
        var remaining = maxBytes - RecentDiagRingBuffer.utf8Size(headerFit)

        if (remaining > 0) {
            val stackCap = minOf(STACK_TRACE_BUDGET_BYTES, remaining)
            val fittedStack = if (RecentDiagRingBuffer.utf8Size(redactedStack) <= stackCap) {
                redactedStack
            } else {
                val suffix = "\n# … stack trace truncated …\n"
                val avail = (stackCap - RecentDiagRingBuffer.utf8Size(suffix)).coerceAtLeast(0)
                RecentDiagRingBuffer.truncatePrefixUtf8(redactedStack, avail) + suffix
            }
            out.append(fittedStack)
            remaining -= RecentDiagRingBuffer.utf8Size(fittedStack)
        }

        val lastLines = recentLines.takeLast(MAX_RECENT_RING_LINES)
        if (lastLines.isNotEmpty() && remaining > 40) {
            val ringHeader = "\n# Recent ring buffer (last ${lastLines.size}):\n"
            val rhBytes = RecentDiagRingBuffer.utf8Size(ringHeader)
            if (remaining > rhBytes) {
                val ringBody = lastLines.joinToString("\n", postfix = "\n") { DiagnosticLogRedactor.redact(it) }
                val fittedRing = RecentDiagRingBuffer.truncateNewestUtf8(ringBody, remaining - rhBytes)
                if (fittedRing.isNotEmpty()) {
                    out.append(ringHeader).append(fittedRing)
                }
            }
        }

        return RecentDiagRingBuffer.truncatePrefixUtf8(out.toString(), maxBytes)
    }

    fun recordCrash(
        crashFile: File,
        threadName: String,
        throwable: Throwable,
        recentLines: List<String>,
        epochMs: Long = System.currentTimeMillis(),
        zone: ZoneId = ZoneId.systemDefault(),
    ) {
        runCatching {
            val payload = formatCrashReport(
                threadName = threadName,
                throwable = throwable,
                recentLines = recentLines,
                epochMs = epochMs,
                zone = zone,
            )
            crashFile.parentFile?.let { parent ->
                if (!parent.isDirectory) parent.mkdirs()
            }
            crashFile.writeText(payload, Charsets.UTF_8)
        }
    }

    fun readRecentCrash(
        crashFile: File,
        nowMs: Long = System.currentTimeMillis(),
        maxAgeMs: Long = INCLUSION_MAX_AGE_MS,
        staleDeleteAgeMs: Long = STALE_DELETE_AGE_MS,
    ): String? {
        if (!crashFile.isFile) return null
        val ageMs = nowMs - crashFile.lastModified()
        if (ageMs > staleDeleteAgeMs) {
            runCatching { crashFile.delete() }
            return null
        }
        if (ageMs > maxAgeMs) return null
        val raw = runCatching { crashFile.readText(Charsets.UTF_8) }.getOrNull()?.trim() ?: return null
        if (raw.isEmpty()) return null
        return RecentDiagRingBuffer.truncatePrefixUtf8(DiagnosticLogRedactor.redact(raw), MAX_CRASH_BYTES)
    }
}
