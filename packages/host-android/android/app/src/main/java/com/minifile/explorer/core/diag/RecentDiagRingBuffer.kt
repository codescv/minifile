package com.minifile.explorer.core.diag

import java.time.ZoneId

data class RecentDiagEntry(
    val epochMs: Long,
    val line: String,
    val utf8Bytes: Int,
)

data class RecentDiagRingStats(
    val entryCount: Int,
    val totalBytes: Int,
    val droppedCount: Long,
)

/**
 * Always-on, pure-JVM in-memory bounded diagnostic ring buffer for MiniFile.
 *
 * - Strictly 0 disk I/O during normal use (completely independent of the opt-in on-disk
 *   [DiagnosticLogger], which stays OFF by default with `totalBytes == 0`).
 * - Bounded by BOTH [maxEntries] (2000) and [maxBytes] (256 KiB UTF-8); evicts oldest entries
 *   whenever either cap is exceeded.
 * - Uses [DiagnosticLogger.formatLine] so timestamps and redaction match the disk log format.
 */
class RecentDiagRingBuffer(
    val maxEntries: Int = DEFAULT_MAX_ENTRIES,
    val maxBytes: Int = DEFAULT_MAX_BYTES,
    private val clock: () -> Long = System::currentTimeMillis,
    private val zone: () -> ZoneId = ZoneId::systemDefault,
) {
    private val lock = Any()
    private val ring = ArrayDeque<RecentDiagEntry>()
    private var currentBytes = 0
    private var droppedCount = 0L

    fun record(tag: String, message: String) {
        val nowMs = clock()
        val cleanTag = tag.trim().ifEmpty { Diag.APP }
        val line = DiagnosticLogger.formatLine(nowMs, zone(), cleanTag, message)
        val byteLen = line.toByteArray(Charsets.UTF_8).size + 1
        synchronized(lock) {
            if (byteLen > maxBytes || maxEntries <= 0) {
                droppedCount++
                return
            }
            while (ring.size >= maxEntries || currentBytes + byteLen > maxBytes) {
                val evicted = ring.removeFirstOrNull() ?: break
                currentBytes -= evicted.utf8Bytes
                droppedCount++
            }
            ring.addLast(RecentDiagEntry(epochMs = nowMs, line = line, utf8Bytes = byteLen))
            currentBytes += byteLen
        }
    }

    fun stats(): RecentDiagRingStats = synchronized(lock) {
        RecentDiagRingStats(entryCount = ring.size, totalBytes = currentBytes, droppedCount = droppedCount)
    }

    /** Returns entries recorded within `[nowMs - windowMs, +inf)` in chronological order. */
    fun snapshotRecent(
        windowMs: Long = DEFAULT_WINDOW_MS,
        nowMs: Long = clock(),
    ): List<String> {
        val cutoff = nowMs - windowMs.coerceAtLeast(0L)
        return synchronized(lock) {
            ring.filter { it.epochMs >= cutoff }.map { it.line }
        }
    }

    /** Returns up to the newest [limit] formatted entries (used by [CrashLogRecorder]). */
    fun snapshotLast(limit: Int = 40): List<String> {
        if (limit <= 0) return emptyList()
        return synchronized(lock) {
            val fromIndex = (ring.size - limit).coerceAtLeast(0)
            val result = ArrayList<String>(ring.size - fromIndex)
            for (i in fromIndex until ring.size) {
                result.add(ring[i].line)
            }
            result
        }
    }

    fun clear() {
        synchronized(lock) {
            ring.clear()
            currentBytes = 0
            droppedCount = 0L
        }
    }

    companion object {
        const val DEFAULT_MAX_ENTRIES = 2_000
        const val DEFAULT_MAX_BYTES = 256 * 1024
        const val DEFAULT_WINDOW_MS = 600_000L

        /**
         * Newest-preserving UTF-8 truncation at clean newline boundaries with
         * `# … truncated <N> earlier bytes …\n`, guaranteed `<= maxBytes` UTF-8 bytes and
         * UTF-8 scalar / UTF-16 surrogate safe.
         */
        fun truncateNewestUtf8(text: String, maxBytes: Int): String {
            if (maxBytes <= 0 || text.isEmpty()) return ""
            val rawBytes = text.toByteArray(Charsets.UTF_8)
            if (rawBytes.size <= maxBytes) return text

            val maxMarkerBytes = "# ${DiagnosticLogRedactor.ELLIPSIS} truncated ${rawBytes.size} earlier bytes ${DiagnosticLogRedactor.ELLIPSIS}\n"
                .toByteArray(Charsets.UTF_8).size
            val budget = maxBytes - maxMarkerBytes
            if (budget <= 0) {
                return truncateSuffixUtf8Raw(rawBytes, maxBytes)
            }

            val minStart = rawBytes.size - budget
            var start = if (minStart > 0 && rawBytes[minStart - 1] == '\n'.code.toByte()) {
                minStart
            } else {
                var nl = -1
                for (i in minStart until rawBytes.size) {
                    if (rawBytes[i] == '\n'.code.toByte()) {
                        nl = i
                        break
                    }
                }
                if (nl >= 0 && nl + 1 < rawBytes.size) {
                    nl + 1
                } else {
                    var s = minStart
                    while (s < rawBytes.size && (rawBytes[s].toInt() and 0xC0) == 0x80) {
                        s++
                    }
                    s
                }
            }
            if (start > rawBytes.size) start = rawBytes.size
            val tail = String(rawBytes, start, rawBytes.size - start, Charsets.UTF_8)
            val marker = "# ${DiagnosticLogRedactor.ELLIPSIS} truncated $start earlier bytes ${DiagnosticLogRedactor.ELLIPSIS}\n"
            return marker + tail
        }

        /** Prefix-preserving UTF-8 truncation, scalar-boundary safe. */
        fun truncatePrefixUtf8(text: String, maxBytes: Int): String {
            if (maxBytes <= 0 || text.isEmpty()) return ""
            val rawBytes = text.toByteArray(Charsets.UTF_8)
            if (rawBytes.size <= maxBytes) return text
            var end = maxBytes
            while (end > 0 && (rawBytes[end].toInt() and 0xC0) == 0x80) {
                end--
            }
            return String(rawBytes, 0, end, Charsets.UTF_8)
        }

        internal fun utf8Size(text: String): Int = text.toByteArray(Charsets.UTF_8).size

        private fun truncateSuffixUtf8Raw(rawBytes: ByteArray, maxBytes: Int): String {
            if (maxBytes <= 0 || rawBytes.isEmpty()) return ""
            var start = (rawBytes.size - maxBytes).coerceAtLeast(0)
            while (start < rawBytes.size && (rawBytes[start].toInt() and 0xC0) == 0x80) {
                start++
            }
            return String(rawBytes, start, rawBytes.size - start, Charsets.UTF_8)
        }
    }
}
