package com.minifile.explorer.core.ops.rar

import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.IOException
import java.util.Random

class RarFuzzTest {
    private val fixtures = listOf(
        "rar4_store.rar",
        "rar4_normal.rar",
        "rar4_solid_best.rar",
        "rar4_ppmd.rar",
        "rar4_filter_e8.rar",
        "rar4_filter_delta.rar",
        "rar4_filter_rgb.rar",
        "rar4_filter_audio.rar",
        "rar5_store.rar",
        "rar5_normal.rar",
        "rar5_solid_best.rar",
        "rar5_filters.rar",
        "rar5_symlink.rar",
    )

    private fun loadResource(name: String): ByteArray {
        val stream = javaClass.getResourceAsStream("/rar/$name")
            ?: throw AssertionError("Missing fixture resource: /rar/$name")
        return stream.use { it.readBytes() }
    }

    @Test
    fun fuzzMutationsOnlyThrowIoExceptionOrSucceed() {
        val rng = Random(20270101L)
        val iterationsPerFixture = 300
        for (name in fixtures) {
            val base = loadResource(name)
            for (iter in 0 until iterationsPerFixture) {
                val mutated: ByteArray = if (iter % 3 == 0 && base.size > 16) {
                    val newLen = rng.nextInt(base.size)
                    base.copyOf(newLen)
                } else {
                    val copy = base.copyOf()
                    val flips = 1 + rng.nextInt(5)
                    repeat(flips) {
                        val pos = rng.nextInt(copy.size)
                        copy[pos] = (copy[pos].toInt() xor (1 shl rng.nextInt(8))).toByte()
                    }
                    copy
                }
                val startMs = System.currentTimeMillis()
                try {
                    val reader = RarArchiveReader(
                        openedVolumeName = name,
                        openVolume = { n, off ->
                            if (n != name) return@RarArchiveReader null
                            val s = off.coerceIn(0L, mutated.size.toLong()).toInt()
                            ByteArrayInputStream(mutated, s, mutated.size - s)
                        },
                        volumeExists = { it == name },
                        maxMemoryBytes = 16L * 1024L * 1024L,
                    )
                    reader.list()
                    reader.extract(want = { true }) { _, stream ->
                        if (stream != null) {
                            val buf = ByteArray(16 * 1024)
                            var total = 0L
                            while (total < 4L * 1024L * 1024L) {
                                val n = stream.read(buf)
                                if (n < 0) break
                                total += n
                            }
                        }
                    }
                } catch (_: IOException) {
                    // Expected for fuzzed inputs
                } catch (t: Throwable) {
                    throw AssertionError("Non-IOException thrown for $name iter $iter: $t", t)
                }
                val elapsed = System.currentTimeMillis() - startMs
                assertTrue("Fuzz case $name iter $iter took ${elapsed}ms (> 2000ms)", elapsed < 2000L)
            }
        }
    }
}
