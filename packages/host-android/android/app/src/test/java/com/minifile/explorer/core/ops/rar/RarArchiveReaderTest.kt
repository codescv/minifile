package com.minifile.explorer.core.ops.rar

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.InputStream
import java.security.MessageDigest

class RarArchiveReaderTest {

    private fun loadResource(name: String): ByteArray {
        val path = "/rar/$name"
        val stream = javaClass.getResourceAsStream(path)
            ?: throw AssertionError("Missing fixture resource: $path")
        return stream.use { it.readBytes() }
    }

    private fun loadManifest(): JSONObject {
        val json = String(loadResource("manifest.json"), Charsets.UTF_8)
        return JSONObject(json).getJSONObject("fixtures")
    }

    private fun sha256Hex(bytes: ByteArray): String {
        val md = MessageDigest.getInstance("SHA-256")
        val digest = md.digest(bytes)
        val sb = StringBuilder(digest.size * 2)
        for (b in digest) sb.append("%02x".format(b))
        return sb.toString()
    }

    private fun openReader(
        openedName: String,
        availableVolumes: Set<String>,
        overrideBytes: Map<String, ByteArray> = emptyMap(),
    ): RarArchiveReader {
        val cache = HashMap<String, ByteArray>()
        fun bytesFor(name: String): ByteArray? {
            if (name !in availableVolumes) return null
            overrideBytes[name]?.let { return it }
            return cache.getOrPut(name) { loadResource(name) }
        }
        return RarArchiveReader(
            openedVolumeName = openedName,
            openVolume = { name, offset ->
                val data = bytesFor(name) ?: return@RarArchiveReader null
                val start = offset.coerceIn(0L, data.size.toLong()).toInt()
                ByteArrayInputStream(data, start, data.size - start)
            },
            volumeExists = { name -> name in availableVolumes },
        )
    }

    @Test
    fun allManifestFixturesMatchOracle() {
        val fixtures = loadManifest()
        val names = fixtures.keys().asSequence().toList().sorted()
        assertTrue("Expected at least 15 fixtures", names.size >= 15)

        val failures = ArrayList<String>()
        for (name in names) {
            try {
                val info = fixtures.getJSONObject(name)
                val volsArr = info.getJSONArray("volumes")
                val vols = (0 until volsArr.length()).map { volsArr.getString(it) }.toSet()
                val expectError = info.optString("expectError", "")
                val reader = openReader(name, vols)

                if (expectError == "encrypted") {
                    try {
                        reader.list()
                        fail("Expected RarEncryptedException for $name")
                    } catch (_: RarEncryptedException) {
                        // ok
                    }
                    continue
                }
                if (expectError == "crc") {
                    try {
                        reader.extract(want = { true }) { _, stream: InputStream? ->
                            stream?.readBytes()
                        }
                        fail("Expected RarCrcException for $name")
                    } catch (_: RarCrcException) {
                        // ok
                    }
                    continue
                }

                val expectedArr = info.getJSONArray("entries")
                val expectedByName = LinkedHashMap<String, JSONObject>()
                for (i in 0 until expectedArr.length()) {
                    val e = expectedArr.getJSONObject(i)
                    expectedByName[e.getString("name")] = e
                }

                val listed = reader.list()
                assertEquals("Entry count mismatch for $name", expectedByName.size, listed.size)
                val listedByName = listed.associateBy { it.name }
                for ((eName, exp) in expectedByName) {
                    val actual = listedByName[eName]
                        ?: throw AssertionError("Missing listed entry $eName in $name")
                    assertEquals("$name:$eName isDirectory", exp.getBoolean("isDirectory"), actual.isDirectory)
                    assertEquals("$name:$eName isSymlink", exp.optBoolean("isSymlink", false), actual.isSymlink)
                    if (!actual.isDirectory && !actual.isSymlink) {
                        assertEquals("$name:$eName size", exp.getLong("size"), actual.unpackedSize)
                    }
                }

                val extracted = HashMap<String, ByteArray>()
                val extractedDirs = HashSet<String>()
                val extractedSymlinks = HashSet<String>()
                reader.extract(want = { true }) { entry, stream ->
                    when {
                        entry.isSymlink -> extractedSymlinks.add(entry.name)
                        entry.isDirectory -> extractedDirs.add(entry.name)
                        else -> {
                            assertNotNull("Expected stream for ${entry.name} in $name", stream)
                            extracted[entry.name] = stream!!.readBytes()
                        }
                    }
                }

                for ((eName, exp) in expectedByName) {
                    when {
                        exp.optBoolean("isSymlink", false) ->
                            assertTrue("$name: expected symlink $eName", eName in extractedSymlinks)
                        exp.getBoolean("isDirectory") ->
                            assertTrue("$name: expected dir $eName", eName in extractedDirs)
                        else -> {
                            val bytes = extracted[eName]
                                ?: throw AssertionError("$name: missing extracted file $eName")
                            assertEquals("$name:$eName extracted size", exp.getLong("size"), bytes.size.toLong())
                            assertEquals("$name:$eName sha256", exp.getString("sha256"), sha256Hex(bytes))
                        }
                    }
                }
            } catch (t: Throwable) {
                failures.add("$name: ${t.javaClass.simpleName}: ${t.message}")
            }
        }
        if (failures.isNotEmpty()) {
            fail("Fixture failures (${failures.size}/${names.size}):\n" + failures.joinToString("\n"))
        }
    }

    @Test
    fun selectedSubsetFromSolidAndNonSolid() {
        val fixtures = loadManifest()
        for (archive in listOf("rar4_normal.rar", "rar4_solid_best.rar", "rar5_normal.rar", "rar5_solid_best.rar")) {
            val info = fixtures.getJSONObject(archive)
            val targetName = "text/second.txt".takeIf { archive.contains("solid") } ?: "nested/a/b/c.txt"
            val exp = (0 until info.getJSONArray("entries").length())
                .map { info.getJSONArray("entries").getJSONObject(it) }
                .first { it.getString("name") == targetName }

            val reader = openReader(archive, setOf(archive))
            val got = ArrayList<Pair<String, ByteArray>>()
            reader.extract(want = { it.name == targetName }) { entry, stream ->
                got.add(entry.name to stream!!.readBytes())
            }
            assertEquals("$archive subset count", 1, got.size)
            assertEquals("$archive subset name", targetName, got[0].first)
            assertEquals("$archive subset sha256", exp.getString("sha256"), sha256Hex(got[0].second))
        }
    }

    @Test
    fun openingPart2RedirectsToPart1() {
        val fixtures = loadManifest()
        val info = fixtures.getJSONObject("rar5_vol.part01.rar")
        val volsArr = info.getJSONArray("volumes")
        val vols = (0 until volsArr.length()).map { volsArr.getString(it) }.toSet()
        val reader = openReader("rar5_vol.part02.rar", vols)
        val listed = reader.list()
        assertEquals(info.getJSONArray("entries").length(), listed.size)
    }

    @Test
    fun missingVolumeThrowsExplicitError() {
        val reader = openReader("rar5_vol.part01.rar", setOf("rar5_vol.part01.rar"))
        try {
            reader.extract(want = { true }) { _, stream -> stream?.readBytes() }
            fail("Expected RarMissingVolumeException")
        } catch (e: RarMissingVolumeException) {
            assertEquals("rar5_vol.part02.rar", e.volumeName)
        }
    }

    @Test
    fun bigTextDecodeThroughput() {
        val reader = openReader("rar4_normal.rar", setOf("rar4_normal.rar"))
        val startMs = System.currentTimeMillis()
        var bytes = 0L
        reader.extract(want = { it.name == "text/big.txt" }) { _, stream ->
            bytes = stream!!.readBytes().size.toLong()
        }
        val elapsedMs = System.currentTimeMillis() - startMs
        assertTrue("Expected big.txt bytes > 100KB", bytes > 100_000L)
        assertTrue("Expected decode under 3000ms, got ${elapsedMs}ms", elapsedMs < 3000L)
    }
}
