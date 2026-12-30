package com.minifile.explorer.bridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Base64

/**
 * Verifies R2-3 AES-256-GCM sealed opaque stream token guarantees:
 * - Zero plaintext path/metadata leakage in token or decoded ciphertext.
 * - Strict base64url charset with no `.` separator and >= 38 chars.
 * - Unique random 12-byte IV per seal.
 * - Exact round-trip on matching AAD route kind.
 * - Tamper, truncation, wrong-key, and cross-route AAD mismatch rejection.
 */
class MiniFileStreamTokenTest {

    @Test
    fun sealedTokenIsOpaqueRandomAndRoundTrips() {
        val sealer = MiniFileStreamToken()
        val path = "file:///storage/emulated/0/DCIM/Camera/SecretVacation_2026.mp4"
        val mtime = 1775044800123L

        val t1 = sealer.seal(StreamTokenKind.MEDIA, path, mtime)
        val t2 = sealer.seal(StreamTokenKind.MEDIA, path, mtime)

        assertTrue("Token must be >= 38 chars, got ${t1.length}", t1.length >= 38)
        assertTrue("Token must be strict base64url without dots", Regex("^[A-Za-z0-9_-]+$").matches(t1))
        assertFalse("Token must not contain separator dot", t1.contains('.'))
        assertNotEquals("Fresh random 12-byte IV must produce distinct tokens", t1, t2)

        // Plaintext path MUST NOT appear in token or its base64url-decoded bytes
        assertFalse(t1.contains("SecretVacation"))
        assertFalse(t1.contains("DCIM"))
        val decodedRaw = String(Base64.getUrlDecoder().decode(t1), Charsets.ISO_8859_1)
        assertFalse(decodedRaw.contains("SecretVacation"))
        assertFalse(decodedRaw.contains("DCIM"))

        val opened = sealer.open(t1, StreamTokenKind.MEDIA)
        assertNotNull(opened)
        assertEquals(StreamTokenKind.MEDIA, opened!!.kind)
        assertEquals(path, opened.canonicalPath)
        assertEquals(mtime, opened.mtimeMs)
    }

    @Test
    fun crossRouteAadMismatchTamperingAndWrongKeyAreRejected() {
        val sealerA = MiniFileStreamToken()
        val sealerB = MiniFileStreamToken()
        val path = "file:///storage/emulated/0/Documents/notes.txt"

        val thumbToken = sealerA.seal(StreamTokenKind.THUMB, path, 42L)

        // AAD route kind mismatch MUST fail GCM authentication
        assertNull(sealerA.open(thumbToken, StreamTokenKind.MEDIA))
        assertNull(sealerA.open(thumbToken, StreamTokenKind.IMAGE))
        assertNull(sealerA.open(thumbToken, StreamTokenKind.TEXT))
        assertNotNull(sealerA.open(thumbToken, StreamTokenKind.THUMB))

        // Different per-launch 256-bit key MUST fail
        assertNull(sealerB.open(thumbToken, StreamTokenKind.THUMB))

        // Single-bit flip in ciphertext/tag MUST fail
        val rawBytes = Base64.getUrlDecoder().decode(thumbToken)
        rawBytes[rawBytes.lastIndex] = (rawBytes[rawBytes.lastIndex].toInt() xor 0x01).toByte()
        val tampered = Base64.getUrlEncoder().withoutPadding().encodeToString(rawBytes)
        assertNull(sealerA.open(tampered, StreamTokenKind.THUMB))

        // Truncated / malformed / null tokens MUST fail
        assertNull(sealerA.open(null, StreamTokenKind.THUMB))
        assertNull(sealerA.open("", StreamTokenKind.THUMB))
        assertNull(sealerA.open("short", StreamTokenKind.THUMB))
        assertNull(sealerA.open("a.b.c", StreamTokenKind.THUMB))
    }
}
