package com.minifile.explorer.core.ops

import com.minifile.explorer.core.vfs.FileSystemRepository
import com.minifile.explorer.core.vfs.LocalFileSystem
import com.minifile.explorer.core.vfs.VfsPath
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class RarArchiverTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    private fun copyFixture(name: String, dir: File): File {
        val stream = javaClass.getResourceAsStream("/rar/$name")
            ?: throw AssertionError("Missing fixture /rar/$name")
        val target = File(dir, name)
        stream.use { input ->
            target.outputStream().use { output -> input.copyTo(output) }
        }
        return target
    }

    @Test
    fun extractNormalAndSkipConflicts() = runBlocking {
        val repo = FileSystemRepository(listOf(LocalFileSystem()))
        val archiver = RarArchiver(repo)
        val rarDir = tempFolder.newFolder("rar")
        val rarFile = copyFixture("rar5_normal.rar", rarDir)
        val rarPath = VfsPath.Local(rarFile.absolutePath)

        val entries = archiver.listEntries(rarPath)
        assertTrue(entries.any { it.name == "docs/readme.txt" })
        assertTrue(entries.any { it.name == "docs/中文名称.txt" })

        val outDir = tempFolder.newFolder("out")
        val outPath = VfsPath.Local(outDir.absolutePath)
        val first = archiver.extract(rarPath, outPath, overwrite = false)
        assertTrue(first.extractedFiles >= 4)
        assertEquals(0, first.unsafeEntriesSkipped)
        assertTrue(File(outDir, "docs/readme.txt").isFile)
        assertTrue(File(outDir, "docs/中文名称.txt").isFile)

        // Second pass with overwrite = false skips all existing files
        val second = archiver.extract(rarPath, outPath, overwrite = false)
        assertEquals(0, second.extractedFiles)
        assertTrue(second.skippedConflicts >= 4)
    }

    @Test
    fun skipsSymlinkEntriesAsUnsafe() = runBlocking {
        val repo = FileSystemRepository(listOf(LocalFileSystem()))
        val archiver = RarArchiver(repo)
        val rarDir = tempFolder.newFolder("rar_sym")
        val rarFile = copyFixture("rar5_symlink.rar", rarDir)
        val rarPath = VfsPath.Local(rarFile.absolutePath)

        val listed = archiver.listEntries(rarPath)
        val linkEntry = listed.first { it.name == "link.txt" }
        assertTrue(linkEntry.isSymlink)

        val outDir = tempFolder.newFolder("out_sym")
        val res = archiver.extract(rarPath, VfsPath.Local(outDir.absolutePath), overwrite = true)
        assertEquals(1, res.extractedFiles)
        assertEquals(1, res.unsafeEntriesSkipped)
        assertTrue(File(outDir, "target.txt").isFile)
        assertFalse(File(outDir, "link.txt").exists())
    }

    @Test
    fun extractsMultiVolumeFromVfsSiblings() = runBlocking {
        val repo = FileSystemRepository(listOf(LocalFileSystem()))
        val archiver = RarArchiver(repo)
        val rarDir = tempFolder.newFolder("rar_vol")
        val p1 = copyFixture("rar5_vol.part01.rar", rarDir)
        copyFixture("rar5_vol.part02.rar", rarDir)
        copyFixture("rar5_vol.part03.rar", rarDir)

        val outDir = tempFolder.newFolder("out_vol")
        val res = archiver.extract(
            VfsPath.Local(p1.absolutePath),
            VfsPath.Local(outDir.absolutePath),
            overwrite = true,
        )
        assertTrue(res.extractedFiles >= 3)
        assertTrue(File(outDir, "text/big.txt").isFile)
        assertTrue(File(outDir, "bin/x86.bin").isFile)
    }
}
