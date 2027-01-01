package com.minifile.explorer.core.ops.rar

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RarVolumeNamingTest {
    @Test
    fun newStylePreservesDigitWidth() {
        assertEquals("archive.part01.rar", RarVolumeNaming.volumeName("archive.part01.rar", 0, newStyle = true))
        assertEquals("archive.part02.rar", RarVolumeNaming.volumeName("archive.part01.rar", 1, newStyle = true))
        assertEquals("archive.part10.rar", RarVolumeNaming.volumeName("archive.part01.rar", 9, newStyle = true))
        assertEquals("archive.part001.rar", RarVolumeNaming.volumeName("archive.part001.rar", 0, newStyle = true))
        assertEquals("archive.part003.rar", RarVolumeNaming.volumeName("archive.part001.rar", 2, newStyle = true))
        assertEquals("archive.part1.rar", RarVolumeNaming.volumeName("archive.part1.rar", 0, newStyle = true))
        assertEquals("archive.part2.rar", RarVolumeNaming.volumeName("archive.part1.rar", 1, newStyle = true))
    }

    @Test
    fun oldStyleSequence() {
        assertEquals("archive.rar", RarVolumeNaming.volumeName("archive.rar", 0, newStyle = false))
        assertEquals("archive.r00", RarVolumeNaming.volumeName("archive.rar", 1, newStyle = false))
        assertEquals("archive.r01", RarVolumeNaming.volumeName("archive.rar", 2, newStyle = false))
        assertEquals("archive.r99", RarVolumeNaming.volumeName("archive.rar", 100, newStyle = false))
        assertEquals("archive.s00", RarVolumeNaming.volumeName("archive.rar", 101, newStyle = false))
        assertEquals("archive.s01", RarVolumeNaming.volumeName("archive.rar", 102, newStyle = false))
    }

    @Test
    fun firstVolumeNameDetection() {
        assertEquals("foo.part01.rar", RarVolumeNaming.firstVolumeName("foo.part03.rar"))
        assertEquals("foo.part1.rar", RarVolumeNaming.firstVolumeName("foo.part2.rar"))
        assertEquals("foo.part001.rar", RarVolumeNaming.firstVolumeName("foo.part017.rar"))
        assertEquals("foo.rar", RarVolumeNaming.firstVolumeName("foo.r02"))
        assertEquals("foo.rar", RarVolumeNaming.firstVolumeName("foo.s00"))
        assertEquals("foo.RAR", RarVolumeNaming.firstVolumeName("foo.R05"))
        assertEquals("foo.rar", RarVolumeNaming.firstVolumeName("foo.rar"))
        assertTrue(RarVolumeNaming.isNewStyle("foo.part01.rar"))
        assertFalse(RarVolumeNaming.isNewStyle("foo.rar"))
    }
}
