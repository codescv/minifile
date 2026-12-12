package com.minifile.explorer.core.diag

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.io.PipedInputStream
import java.io.PipedOutputStream
import java.time.Instant
import java.time.LocalDateTime
import java.time.ZoneOffset
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ProcessLogcatReaderTest {

    @Test
    fun buildCommandUsesExactPidAndThreadtimeArguments() {
        assertEquals(
            listOf("logcat", "-d", "-v", "threadtime", "-t", "500", "--pid=5150"),
            AndroidLogcatReader.buildCommand(pid = 5150, maxLines = 500),
        )
    }

    @Test
    fun jan1YearRolloverKeepsRecentDec31LinesAndDropsOlderOnes() {
        val zone = ZoneOffset.ofHours(8)
        val jan1NowMs = LocalDateTime.of(2026, 1, 1, 0, 2, 0, 0).atZone(zone).toInstant().toEpochMilli()

        val rawLines = listOf(
            "--------- beginning of main",
            "12-31 23:40:00.000  1000  1000 I Files: old dec 31 entry",
            "    at com.minifile.Old.run(Old.kt:1)",
            "12-31 23:58:30.500  1000  1000 E Files: error https://u:pw99@dav.example.org/x",
            "    at com.minifile.Transfer.send(Transfer.kt:88)",
            "01-01 00:01:15.250  1000  1000 W Files: retried after midnight",
        )

        val filtered = LogcatFilter.filterRecent(
            rawLines = rawLines,
            nowMs = jan1NowMs,
            zone = zone,
            windowMs = 600_000L,
        )
        assertEquals(3, filtered.size)
        assertTrue(filtered[0].contains("12-31 23:58:30.500"))
        assertTrue(filtered[0].contains("https://u:<redacted>@dav.example.org/x"))
        assertFalse(filtered[0].contains("pw99"))
        assertTrue(filtered[1].contains("at com.minifile.Transfer.send"))
        assertTrue(filtered[2].contains("01-01 00:01:15.250"))

        val dec31Epoch = LogcatFilter.parseThreadtimeEpochMs(rawLines[3], jan1NowMs, zone)!!
        val dec31Zdt = Instant.ofEpochMilli(dec31Epoch).atZone(zone)
        assertEquals(2025, dec31Zdt.year)
        assertEquals(12, dec31Zdt.monthValue)
        assertEquals(31, dec31Zdt.dayOfMonth)
    }

    @Test
    fun drainsLargeStdoutOver128KiBBeforeWaitForWithoutDeadlocking() {
        val zone = ZoneOffset.UTC
        val nowMs = LocalDateTime.of(2026, 6, 15, 12, 10, 0, 0).atZone(zone).toInstant().toEpochMilli()
        val pipeOut = PipedOutputStream()
        val pipeIn = PipedInputStream(pipeOut, 4096)
        val writerDone = CountDownLatch(1)
        val destroyed = AtomicBoolean(false)

        val producer = Thread {
            try {
                pipeOut.bufferedWriter(Charsets.UTF_8).use { w ->
                    repeat(1_000) { i ->
                        w.write("06-15 12:09:50.000  100  100 I Files: bulk-line-%04d %s\n".format(i, "x".repeat(140)))
                    }
                }
            } finally {
                writerDone.countDown()
            }
        }
        producer.start()

        val fakeProcess = object : Process() {
            override fun getOutputStream(): OutputStream = ByteArrayOutputStream()
            override fun getInputStream(): InputStream = pipeIn
            override fun getErrorStream(): InputStream = ByteArrayInputStream(ByteArray(0))
            override fun waitFor(): Int {
                writerDone.await(5, TimeUnit.SECONDS)
                return 0
            }
            override fun waitFor(timeout: Long, unit: TimeUnit): Boolean = writerDone.await(timeout, unit)
            override fun exitValue(): Int = 0
            override fun destroy() { destroyed.set(true) }
            override fun destroyForcibly(): Process {
                destroyed.set(true)
                return this
            }
        }

        val capturedCmd = mutableListOf<String>()
        val reader = AndroidLogcatReader(
            clock = { nowMs },
            zone = { zone },
            processStarter = { cmd ->
                capturedCmd.addAll(cmd)
                fakeProcess
            },
        )

        val result = reader.readRecent(pid = 888, windowMs = 600_000L, maxLines = 500, timeoutMs = 5_000L)
        assertTrue(writerDone.await(2, TimeUnit.SECONDS))
        assertEquals(listOf("logcat", "-d", "-v", "threadtime", "-t", "500", "--pid=888"), capturedCmd)
        assertTrue(result.isNotEmpty())
        assertTrue(result.last().contains("bulk-line-0999"))
        assertTrue(result.sumOf { it.toByteArray(Charsets.UTF_8).size + 1 } <= ProcessLogcatReader.DEFAULT_MAX_BYTES)
        assertTrue(destroyed.get())
    }

    @Test
    fun watchdogForciblyDestroysHangingProcessAtTimeout() {
        val pipeOut = PipedOutputStream()
        val pipeIn = PipedInputStream(pipeOut)
        val destroyedForcibly = AtomicBoolean(false)

        val hangingProcess = object : Process() {
            override fun getOutputStream(): OutputStream = ByteArrayOutputStream()
            override fun getInputStream(): InputStream = pipeIn
            override fun getErrorStream(): InputStream = ByteArrayInputStream(ByteArray(0))
            override fun waitFor(): Int = 0
            override fun exitValue(): Int = 0
            override fun destroy() {
                runCatching { pipeOut.close() }
                runCatching { pipeIn.close() }
            }
            override fun destroyForcibly(): Process {
                destroyedForcibly.set(true)
                runCatching { pipeOut.close() }
                runCatching { pipeIn.close() }
                return this
            }
        }

        val reader = AndroidLogcatReader(processStarter = { hangingProcess })
        val t0 = System.nanoTime()
        val lines = reader.readRecent(pid = 999, timeoutMs = 150L)
        val elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - t0)

        assertTrue(destroyedForcibly.get())
        assertTrue("Expected prompt timeout return, took ${elapsedMs}ms", elapsedMs < 2_000L)
        assertTrue(lines.isEmpty())
    }
}
