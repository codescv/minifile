package com.minifile.explorer.core.diag

import java.io.IOException
import java.time.Instant
import java.time.LocalDateTime
import java.time.ZoneId
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Injectable interface for reading recent process-scoped Android logcat lines so JVM unit tests
 * never exec `logcat`.
 */
interface ProcessLogcatReader {
    fun readRecent(
        pid: Int,
        windowMs: Long = RecentDiagRingBuffer.DEFAULT_WINDOW_MS,
        maxLines: Int = DEFAULT_MAX_LINES,
        timeoutMs: Long = DEFAULT_TIMEOUT_MS,
    ): List<String>

    companion object {
        const val DEFAULT_MAX_LINES = 500
        const val DEFAULT_TIMEOUT_MS = 2_000L
        const val DEFAULT_MAX_BYTES = 64 * 1024
    }
}

/** Pure-JVM parser/filter for `logcat -v threadtime` output with Jan-1 year rollover & redaction. */
object LogcatFilter {
    private val THREADTIME_PREFIX = Regex("""^(\d{2})-(\d{2})\s+(\d{2}):(\d{2}):(\d{2})\.(\d{3})\s+""")
    private const val FUTURE_ROLLOVER_THRESHOLD_MS = 24L * 60L * 60L * 1000L

    fun parseThreadtimeEpochMs(
        line: String,
        nowMs: Long,
        zone: ZoneId = ZoneId.systemDefault(),
    ): Long? {
        val m = THREADTIME_PREFIX.find(line) ?: return null
        val month = m.groupValues[1].toIntOrNull() ?: return null
        val day = m.groupValues[2].toIntOrNull() ?: return null
        val hour = m.groupValues[3].toIntOrNull() ?: return null
        val minute = m.groupValues[4].toIntOrNull() ?: return null
        val second = m.groupValues[5].toIntOrNull() ?: return null
        val millis = m.groupValues[6].toIntOrNull() ?: return null

        val nowYear = Instant.ofEpochMilli(nowMs).atZone(zone).year

        fun toEpoch(year: Int): Long? = runCatching {
            LocalDateTime.of(year, month, day, hour, minute, second, millis * 1_000_000)
                .atZone(zone)
                .toInstant()
                .toEpochMilli()
        }.getOrNull()

        val candidate = toEpoch(nowYear) ?: return toEpoch(nowYear - 1)
        return if (candidate > nowMs + FUTURE_ROLLOVER_THRESHOLD_MS) {
            toEpoch(nowYear - 1) ?: candidate
        } else {
            candidate
        }
    }

    fun filterRecent(
        rawLines: List<String>,
        nowMs: Long,
        zone: ZoneId = ZoneId.systemDefault(),
        windowMs: Long = RecentDiagRingBuffer.DEFAULT_WINDOW_MS,
        maxLines: Int = ProcessLogcatReader.DEFAULT_MAX_LINES,
        maxBytes: Int = ProcessLogcatReader.DEFAULT_MAX_BYTES,
    ): List<String> {
        if (rawLines.isEmpty() || maxLines <= 0 || maxBytes <= 0) return emptyList()
        val cutoff = nowMs - windowMs.coerceAtLeast(0L)
        val kept = ArrayDeque<String>()
        var keptBytes = 0
        var keepingContinuation = false

        for (raw in rawLines) {
            if (raw.startsWith("--------- beginning of ")) {
                keepingContinuation = false
                continue
            }
            val ts = parseThreadtimeEpochMs(raw, nowMs, zone)
            val include = if (ts != null) {
                val withinWindow = ts >= cutoff
                keepingContinuation = withinWindow
                withinWindow
            } else {
                keepingContinuation && raw.isNotBlank()
            }
            if (!include) continue

            val redacted = DiagnosticLogRedactor.redact(raw)
            val lineBytes = redacted.toByteArray(Charsets.UTF_8).size + 1
            if (lineBytes > maxBytes) continue
            while (kept.size >= maxLines || keptBytes + lineBytes > maxBytes) {
                val oldest = kept.removeFirstOrNull() ?: break
                keptBytes -= oldest.toByteArray(Charsets.UTF_8).size + 1
            }
            kept.addLast(redacted)
            keptBytes += lineBytes
        }
        return kept.toList()
    }
}

/**
 * Deadlock-free production logcat collector.
 *
 * Launches `logcat -d -v threadtime -t <maxLines> --pid=<pid>` with `redirectErrorStream(true)`,
 * drains stdout continuously on the worker thread BEFORE calling `waitFor(...)` (preventing 64 KiB
 * pipe deadlocks), and runs a separate watchdog calling `destroyForcibly()` at [timeoutMs].
 */
class AndroidLogcatReader(
    private val clock: () -> Long = System::currentTimeMillis,
    private val zone: () -> ZoneId = ZoneId::systemDefault,
    private val maxBytes: Int = ProcessLogcatReader.DEFAULT_MAX_BYTES,
    private val processStarter: (List<String>) -> Process = { cmd ->
        ProcessBuilder(cmd)
            .redirectErrorStream(true)
            .start()
    },
) : ProcessLogcatReader {

    override fun readRecent(
        pid: Int,
        windowMs: Long,
        maxLines: Int,
        timeoutMs: Long,
    ): List<String> {
        if (pid <= 0 || maxLines <= 0) return emptyList()
        val cmd = buildCommand(pid, maxLines)
        val process = runCatching { processStarter(cmd) }.getOrNull() ?: return emptyList()

        val timedOut = AtomicBoolean(false)
        val finished = AtomicBoolean(false)
        val watchdog = Thread({
            val deadlineNs = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMs.coerceAtLeast(1L))
            try {
                while (!finished.get()) {
                    val remainingMs = TimeUnit.NANOSECONDS.toMillis(deadlineNs - System.nanoTime())
                    if (remainingMs <= 0L) {
                        timedOut.set(true)
                        runCatching { process.destroyForcibly() }
                        runCatching { process.inputStream.close() }
                        break
                    }
                    Thread.sleep(remainingMs.coerceAtMost(25L))
                }
            } catch (_: InterruptedException) {
                // Normal cancellation when drain finishes before timeout.
            }
        }, "minifile-logcat-watchdog").apply { isDaemon = true }
        watchdog.start()

        val rawBuffer = ArrayDeque<String>()
        val rawLineCap = (maxLines * 4).coerceAtLeast(1_000)
        try {
            process.inputStream.bufferedReader(Charsets.UTF_8).use { reader ->
                while (!timedOut.get()) {
                    val line = try {
                        reader.readLine()
                    } catch (_: IOException) {
                        break
                    } ?: break
                    if (rawBuffer.size >= rawLineCap) {
                        rawBuffer.removeFirstOrNull()
                    }
                    rawBuffer.addLast(line)
                }
            }
            if (!timedOut.get()) {
                runCatching { process.waitFor(200L, TimeUnit.MILLISECONDS) }
            }
        } finally {
            finished.set(true)
            watchdog.interrupt()
            runCatching { process.inputStream.close() }
            runCatching { process.errorStream.close() }
            runCatching { process.outputStream.close() }
            runCatching { process.destroyForcibly() }
        }

        return LogcatFilter.filterRecent(
            rawLines = rawBuffer.toList(),
            nowMs = clock(),
            zone = zone(),
            windowMs = windowMs,
            maxLines = maxLines,
            maxBytes = maxBytes,
        )
    }

    companion object {
        fun buildCommand(pid: Int, maxLines: Int = ProcessLogcatReader.DEFAULT_MAX_LINES): List<String> =
            listOf("logcat", "-d", "-v", "threadtime", "-t", maxLines.toString(), "--pid=$pid")
    }
}
