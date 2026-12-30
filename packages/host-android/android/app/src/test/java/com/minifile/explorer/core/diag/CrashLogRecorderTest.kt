package com.minifile.explorer.core.diag

import java.time.ZoneOffset
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class CrashLogRecorderTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private val baseMs = 1_795_655_112_345L

    @Test
    fun zeroDiskWritesOccurWhenNoCrashHappens() {
        val filesDir = tempFolder.newFolder("files")
        val crashFile = CrashLogRecorder.crashFileIn(filesDir)

        CrashLogRecorder.createHandler(
            crashFile = crashFile,
            recentLinesProvider = { emptyList() },
            previousHandler = null,
            clock = { baseMs },
            zone = { ZoneOffset.UTC },
        )
        assertNull(CrashLogRecorder.readRecentCrash(crashFile, nowMs = baseMs))
        assertFalse(crashFile.parentFile!!.exists())
        assertFalse(crashFile.exists())
    }

    @Test
    fun uncaughtExceptionWritesRedactedCrashFileCappedAt32KiBAndChainsPreviousHandler() {
        val filesDir = tempFolder.newFolder("files_crash")
        val crashFile = CrashLogRecorder.crashFileIn(filesDir)
        var chainedThread: String? = null
        var chainedThrowable: Throwable? = null

        val ringLines = (0 until 60).map { i ->
            "2026-11-26T01:05:12.000+00:00 [VFS] line-$i ftp_password=Secret$i " + "x".repeat(400)
        }
        val handler = CrashLogRecorder.createHandler(
            crashFile = crashFile,
            recentLinesProvider = { ringLines },
            previousHandler = Thread.UncaughtExceptionHandler { t, e ->
                chainedThread = t.name
                chainedThrowable = e
            },
            clock = { baseMs },
            zone = { ZoneOffset.UTC },
        )

        val boom = IllegalStateException("Upload failed Authorization: Bearer superSecretToken987654")
        handler.uncaughtException(Thread("transfer-2"), boom)

        assertEquals("transfer-2", chainedThread)
        assertEquals(boom, chainedThrowable)

        assertTrue(crashFile.isFile)
        val rawBytes = crashFile.readBytes()
        assertTrue("Crash file must be <= 32 KiB, got ${rawBytes.size}", rawBytes.size <= CrashLogRecorder.MAX_CRASH_BYTES)
        val content = rawBytes.toString(Charsets.UTF_8)
        assertTrue(content.contains("IllegalStateException"))
        assertTrue(content.contains("Authorization: Bearer <redacted>"))
        assertFalse(content.contains("superSecretToken987654"))
        assertFalse(content.contains("Secret59"))
        assertTrue(content.contains("line-59"))
        assertFalse(content.contains("line-0 "))
    }

    @Test
    fun readRecentCrashHonors30MinWindowAndLazilyDeletesAfter24h() {
        val filesDir = tempFolder.newFolder("files_age")
        val crashFile = CrashLogRecorder.crashFileIn(filesDir)
        CrashLogRecorder.recordCrash(
            crashFile = crashFile,
            threadName = "main",
            throwable = RuntimeException("boom pass=12345"),
            recentLines = listOf("2026-11-26T01:05:00.000+00:00 [APP] before crash"),
            epochMs = baseMs,
            zone = ZoneOffset.UTC,
        )
        assertTrue(crashFile.setLastModified(baseMs))

        val included = CrashLogRecorder.readRecentCrash(crashFile, nowMs = baseMs + 29L * 60L * 1000L)
        assertNotNull(included)
        assertTrue(included!!.contains("pass=<redacted>"))
        assertFalse(included.contains("12345"))

        assertNull(CrashLogRecorder.readRecentCrash(crashFile, nowMs = baseMs + 31L * 60L * 1000L))
        assertTrue(crashFile.exists())

        assertNull(CrashLogRecorder.readRecentCrash(crashFile, nowMs = baseMs + 25L * 60L * 60L * 1000L))
        assertFalse(crashFile.exists())
    }
}
