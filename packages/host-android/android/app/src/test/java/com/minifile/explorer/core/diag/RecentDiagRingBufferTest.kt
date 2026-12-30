package com.minifile.explorer.core.diag

import java.io.File
import java.time.ZoneOffset
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class RecentDiagRingBufferTest {

    @get:Rule
    val tmp = TemporaryFolder()

    // 2026-11-26T01:05:12.345Z
    private val baseMs = 1_795_655_112_345L

    private val env = DiagnosticEnvironment(
        appVersion = "1.1.1",
        versionCode = 10101,
        platform = "Android 15 (SDK 35)",
        device = "Google Pixel 9",
        interfaces = listOf("wlan0 10.0.0.5/24"),
        discoverable = true,
        httpServer = "stopped",
        ftpServer = "stopped",
    )

    @After
    fun tearDown() {
        Diag.install(null, RecentDiagRingBuffer())
    }

    @Test
    fun ringBufferEnforces2000EntriesAnd256KiBCapsByEvictingOldest() {
        var now = baseMs
        val ring = RecentDiagRingBuffer(clock = { now }, zone = { ZoneOffset.UTC })

        repeat(5_000) { i ->
            now = baseMs + i
            ring.record(Diag.VFS, "event-$i")
        }
        val stats = ring.stats()
        assertEquals(RecentDiagRingBuffer.DEFAULT_MAX_ENTRIES, stats.entryCount)
        assertEquals(3_000L, stats.droppedCount)
        assertTrue(stats.totalBytes <= RecentDiagRingBuffer.DEFAULT_MAX_BYTES)
        val snap = ring.snapshotRecent(windowMs = 600_000L, nowMs = now)
        assertTrue(snap.first().endsWith("event-3000"))
        assertTrue(snap.last().endsWith("event-4999"))

        // > 512 KiB input -> strictly bounded <= 256 KiB UTF-8
        val bigRing = RecentDiagRingBuffer(clock = { now }, zone = { ZoneOffset.UTC })
        val chunk = "x".repeat(1_000)
        repeat(600) { i ->
            now = baseMs + i
            bigRing.record(Diag.PEER, "item=$i $chunk")
        }
        val bigStats = bigRing.stats()
        assertTrue("Expected <= 256 KiB, got ${bigStats.totalBytes}", bigStats.totalBytes <= RecentDiagRingBuffer.DEFAULT_MAX_BYTES)
        assertTrue(bigStats.entryCount <= RecentDiagRingBuffer.DEFAULT_MAX_ENTRIES)
        assertTrue(bigStats.droppedCount > 0L)
        assertTrue(bigRing.snapshotLast(1).first().contains("item=599"))
    }

    @Test
    fun dualModeBreadcrumbsWriteZeroDiskBytesWhenVerboseLoggingIsOff() {
        val dir = File(tmp.root, "diag_off")
        var now = baseMs
        val diskLogger = DiagnosticLogger(dir, clock = { now }, zone = { ZoneOffset.UTC })
        val ring = RecentDiagRingBuffer(clock = { now }, zone = { ZoneOffset.UTC })
        try {
            Diag.install(diskLogger, ring)
            assertFalse(diskLogger.enabled)
            Diag.breadcrumb(Diag.APP, "launch v1.1.1")
            Diag.breadcrumb(Diag.VFS) { "ftp connect ftp://alice:secret123@dav.example.org/dir" }
            diskLogger.flush()

            assertEquals(0L, diskLogger.totalBytes)
            assertFalse("diagnostic.log must not exist when verbose logging is OFF", File(dir, DiagnosticLogger.FILE_NAME).exists())
            val recent = ring.snapshotRecent(nowMs = now)
            assertEquals(2, recent.size)
            assertTrue(recent[0].contains("[APP] launch v1.1.1"))
            assertTrue(recent[1].contains("ftp://alice:<redacted>@dav.example.org/dir"))
            assertFalse(recent[1].contains("secret123"))
            assertTrue(diskLogger.readRecentTail(nowMs = now).isEmpty())
        } finally {
            diskLogger.shutdown()
        }
    }

    @Test
    fun dualModeMergesRecentDiskTailOnlyWithin10MinAndRespects192KiBCap() {
        val dir = File(tmp.root, "diag_on")
        var now = baseMs - 900_000L // 15 min ago
        val diskLogger = DiagnosticLogger(dir, clock = { now }, zone = { ZoneOffset.ofHours(8) })
        val ring = RecentDiagRingBuffer(clock = { now }, zone = { ZoneOffset.ofHours(8) })
        try {
            Diag.install(diskLogger, ring)
            diskLogger.setEnabled(true)
            // Old entries (15 min ago) -> excluded from both ring and disk tail!
            Diag.breadcrumb(Diag.APP, "old-ring-entry")
            Diag.log(Diag.BLE) { "old-disk-entry" }

            // Recent entries (within last 10 min) -> included!
            for (i in 0 until 600) {
                now = baseMs - 120_000L + i * 100L
                Diag.breadcrumb(Diag.PEER, "ring-evt-%04d %s".format(i, "r".repeat(160)))
                Diag.log(Diag.BLE) { "disk-evt-%04d %s".format(i, "d".repeat(160)) }
            }
            diskLogger.flush()

            val ringLines = ring.snapshotRecent(nowMs = baseMs)
            val diskTail = diskLogger.readRecentTail(nowMs = baseMs)
            assertTrue(ringLines.none { it.contains("old-ring-entry") })
            assertTrue(diskTail.none { it.contains("old-disk-entry") })
            assertTrue(diskTail.any { it.contains("disk-evt-0599") })

            val sysLines = (0 until 500).map { i ->
                "11-26 09:05:10.000  1000  1000 I MiniFile: sys-%04d %s".format(i, "s".repeat(180))
            }
            val crash = "# Crash captured: 2026-11-26T09:00:00.000+08:00\nRuntimeException: pass=CrashPw99\n"

            val composed = DiagnosticExport.composeFeedbackLog(
                subject = "minifile: [v1.1.1] Transfer stalled",
                userTitle = "Transfer stalled",
                userDescription = "Stalled at 80% with ftp_password=MySecret",
                env = env,
                generatedAtMs = baseMs,
                zone = ZoneOffset.ofHours(8),
                ringStats = ring.stats(),
                ringLines = ringLines,
                verboseDiskTailLines = diskTail,
                previousCrash = crash,
                systemLogLines = sysLines,
                localeTag = "en",
                uptimeMs = 95_000L,
            )

            val utf8Len = composed.toByteArray(Charsets.UTF_8).size
            assertTrue("Expected <= 192 KiB, got $utf8Len bytes", utf8Len <= DiagnosticExport.FEEDBACK_MAX_BYTES)
            assertTrue(composed.startsWith("# MiniFile Diagnostic Log\n"))
            assertTrue(composed.contains("Subject: minifile: [v1.1.1] Transfer stalled\n"))
            assertTrue(composed.contains("Project: minifile\n"))
            assertTrue(composed.contains("ftp_password=<redacted>"))
            assertFalse(composed.contains("MySecret"))
            assertFalse(composed.contains("CrashPw99"))
            assertFalse(composed.contains("old-ring-entry"))
            assertFalse(composed.contains("old-disk-entry"))
            assertTrue(composed.contains("[PREVIOUS CRASH]\n"))
            assertTrue(composed.contains("[APP RING BUFFER — last 10m]\n"))
            assertTrue(composed.contains("[VERBOSE DISK LOG TAIL — last 10m]\n"))
            assertTrue(composed.contains("[SYSTEM LOG — last 10m]\n"))
            assertTrue(composed.contains("# … truncated "))
            assertTrue(composed.contains("ring-evt-0599"))
            assertTrue(composed.contains("disk-evt-0599"))
            assertTrue(composed.contains("sys-0499"))
        } finally {
            diskLogger.shutdown()
        }
    }

    @Test
    fun truncateNewestUtf8PreservesCleanMultibyteBoundaries() {
        val text = "😀中文ログテスト".repeat(500)
        val out = RecentDiagRingBuffer.truncateNewestUtf8(text, 200)
        assertTrue(out.toByteArray(Charsets.UTF_8).size <= 200)
        assertFalse(out.contains('\uFFFD'))
        val tail = out.substringAfter("earlier bytes …\n")
        assertFalse(Character.isLowSurrogate(tail.first()))
    }
}
