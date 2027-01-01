// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
package com.minifile.explorer.core.ops.rar

import java.nio.charset.Charset
import java.util.Calendar
import java.util.TimeZone

internal data class RarMainHeader(
    val isVolume: Boolean,
    val isNewNumbering: Boolean,
    val isFirstVolume: Boolean,
    val isSolid: Boolean,
    val volumeNumber: Long,
)

internal data class RarBlockFileHeader(
    val entry: RarEntry,
    val dataOffset: Long,
    val packedSize: Long,
    val splitBefore: Boolean,
    val splitAfter: Boolean,
    val partCrc32: Long?,
)

internal sealed class RarParsedBlock {
    data class Main(val header: RarMainHeader, val nextOffset: Long) : RarParsedBlock()
    data class File(val header: RarBlockFileHeader, val nextOffset: Long) : RarParsedBlock()
    data class EndArc(val hasNextVolume: Boolean, val nextOffset: Long) : RarParsedBlock()
    data class Skip(val nextOffset: Long) : RarParsedBlock()
}

internal object RarHeaderReader {
    private const val MAX_HEADER_SIZE = 2 * 1024 * 1024
    private const val RAR5_BASE_WINDOW = 0x20000L // 128 KiB
    private const val FILETIME_EPOCH_DIFF_100NS = 116444736000000000L

    private val GB18030: Charset? = runCatching { Charset.forName("GB18030") }.getOrNull()

    fun readNextBlock(format: Int, stream: RarVolumeStream): RarParsedBlock? = when (format) {
        RarFormat.RAR4 -> readRar4Block(stream)
        RarFormat.RAR5 -> readRar5Block(stream)
        else -> throw RarUnsupportedException("Not a supported RAR archive")
    }

    private fun readRar4Block(stream: RarVolumeStream): RarParsedBlock? {
        val base = ByteArray(7)
        if (!stream.readFullyOrNull(base, 0, 7)) return null
        val blockStart = stream.position - 7
        val type = base[2].toInt() and 0xFF
        val flags = u16(base, 3)
        val headerSize = u16(base, 5)
        if (headerSize < 7 || headerSize > MAX_HEADER_SIZE) {
            throw RarCorruptException("Invalid RAR4 header size: $headerSize")
        }

        val restLen = headerSize - 7
        val rest = ByteArray(restLen)
        if (restLen > 0) stream.readFully(rest, 0, restLen)

        val hasAddSize = (flags and 0x8000) != 0 || type == 0x74 || type == 0x7A
        val addSizeLow = if (hasAddSize && rest.size >= 4) u32(rest, 0) else 0L

        return when (type) {
            0x73 -> { // MAIN
                if ((flags and 0x0080) != 0) throw RarEncryptedException()
                val header = RarMainHeader(
                    isVolume = (flags and 0x0001) != 0,
                    isNewNumbering = (flags and 0x0010) != 0,
                    isFirstVolume = (flags and 0x0100) != 0,
                    isSolid = (flags and 0x0008) != 0,
                    volumeNumber = 0L,
                )
                RarParsedBlock.Main(header, blockStart + headerSize + addSizeLow)
            }
            0x74 -> { // FILE
                if (rest.size < 25) {
                    throw RarCorruptException("Truncated RAR4 file header")
                }
                var pos = 0
                val packSizeLow = u32(rest, pos); pos += 4
                val unpSizeLow = u32(rest, pos); pos += 4
                val hostOs = rest[pos++].toInt() and 0xFF
                val fileCrc = u32(rest, pos); pos += 4
                val dosTime = u32(rest, pos); pos += 4
                val unpVer = rest[pos++].toInt() and 0xFF
                val method = rest[pos++].toInt() and 0xFF
                val nameSize = u16(rest, pos); pos += 2
                val attr = u32(rest, pos); pos += 4

                var packSize = packSizeLow
                var unpSize = unpSizeLow
                if ((flags and 0x0100) != 0) { // LHD_LARGE
                    if (pos + 8 > rest.size) throw RarCorruptException("Truncated RAR4 high sizes")
                    packSize = packSize or (u32(rest, pos) shl 32); pos += 4
                    unpSize = unpSize or (u32(rest, pos) shl 32); pos += 4
                }
                if (pos + nameSize > rest.size) {
                    throw RarCorruptException("Truncated RAR4 filename")
                }
                val nameBytes = rest.copyOfRange(pos, pos + nameSize)
                pos += nameSize

                val isUnicode = (flags and 0x0200) != 0
                val rawName = decodeRar4Name(nameBytes, isUnicode).replace('\\', '/')
                val isDir = ((flags and 0x00E0) == 0x00E0) ||
                    (hostOs == 3 && (attr and 0xF000L) == 0x4000L)
                val isSymlink = hostOs == 3 && (attr and 0xF000L) == 0xA000L
                val isEncrypted = (flags and 0x0004) != 0
                val isSolid = (flags and 0x0010) != 0
                val splitBefore = (flags and 0x0001) != 0
                val splitAfter = (flags and 0x0002) != 0
                val dictBits = (flags ushr 5) and 7
                val dictSize = if (isDir) 0L else (65536L shl dictBits)

                var mtimeMs = dosTimeToEpochMs(dosTime)
                if ((flags and 0x0400) != 0 && pos + 8 <= rest.size) {
                    pos += 8 // skip SALT
                }
                if ((flags and 0x1000) != 0 && pos + 2 <= rest.size) {
                    mtimeMs = parseRar4ExtTime(rest, pos, dosTime, mtimeMs)
                }

                val dataOffset = blockStart + headerSize
                val nextOffset = dataOffset + packSize
                val entry = RarEntry(
                    name = rawName,
                    isDirectory = isDir,
                    isSymlink = isSymlink,
                    unpackedSize = unpSize,
                    packedSize = packSize,
                    mtimeMs = mtimeMs,
                    crc32 = fileCrc,
                    hasBlake2 = false,
                    solid = isSolid,
                    unpackVersion = unpVer,
                    method = method,
                    dictSize = dictSize,
                    encrypted = isEncrypted,
                    hostOs = hostOs,
                    attributes = attr,
                )
                RarParsedBlock.File(
                    RarBlockFileHeader(
                        entry = entry,
                        dataOffset = dataOffset,
                        packedSize = packSize,
                        splitBefore = splitBefore,
                        splitAfter = splitAfter,
                        partCrc32 = fileCrc,
                    ),
                    nextOffset = nextOffset,
                )
            }
            0x7B -> { // ENDARC
                val hasNext = (flags and 0x0001) != 0
                RarParsedBlock.EndArc(hasNextVolume = hasNext, nextOffset = blockStart + headerSize + addSizeLow)
            }
            else -> {
                RarParsedBlock.Skip(blockStart + headerSize + addSizeLow)
            }
        }
    }

    private fun readRar5Block(stream: RarVolumeStream): RarParsedBlock? {
        val crcBytes = ByteArray(4)
        if (!stream.readFullyOrNull(crcBytes, 0, 4)) return null
        val expectedCrc = u32(crcBytes, 0)
        val sizePair = readVintTracked(stream)
        val hdrSizeLong = sizePair.first
        val hdrSizeBytes = sizePair.second
        if (hdrSizeLong <= 0L || hdrSizeLong > MAX_HEADER_SIZE) {
            throw RarCorruptException("Invalid RAR5 header size: $hdrSizeLong")
        }
        val hdrSize = hdrSizeLong.toInt()
        val hdrBuf = ByteArray(hdrSize)
        stream.readFully(hdrBuf, 0, hdrSize)
        val headerEndPos = stream.position

        // Verify RAR5 header CRC32 (covers vint headerSize bytes + hdrBuf)
        var crc = RarCrc32.update(0, hdrSizeBytes, 0, hdrSizeBytes.size)
        crc = RarCrc32.update(crc, hdrBuf, 0, hdrBuf.size)
        val actualCrc = crc.toLong() and 0xFFFFFFFFL
        if (actualCrc != expectedCrc) {
            throw RarCorruptException("RAR5 header CRC32 mismatch")
        }

        val r = ByteSliceReader(hdrBuf)
        val type = r.readVint()
        val flags = r.readVint()
        val hasExtra = (flags and 0x0001L) != 0L
        val hasData = (flags and 0x0002L) != 0L
        val splitBefore = (flags and 0x0008L) != 0L
        val splitAfter = (flags and 0x0010L) != 0L

        val extraSize = if (hasExtra) r.readVint() else 0L
        if (extraSize < 0L || extraSize > hdrSize.toLong()) {
            throw RarCorruptException("Invalid RAR5 extra area size")
        }
        val dataSize = if (hasData) r.readVint() else 0L
        if (dataSize < 0L) {
            throw RarCorruptException("Invalid RAR5 data size")
        }

        val nextOffset = headerEndPos + dataSize
        return when (type) {
            1L -> { // MAIN
                val archFlags = r.readVint()
                val isVol = (archFlags and 0x0001L) != 0L
                val hasVolNo = (archFlags and 0x0002L) != 0L
                val isSolid = (archFlags and 0x0004L) != 0L
                val volNo = if (hasVolNo) r.readVint() else 0L
                RarParsedBlock.Main(
                    RarMainHeader(
                        isVolume = isVol,
                        isNewNumbering = true,
                        isFirstVolume = volNo == 0L,
                        isSolid = isSolid,
                        volumeNumber = volNo,
                    ),
                    nextOffset = nextOffset,
                )
            }
            4L -> { // CRYPT (encrypted headers)
                throw RarEncryptedException()
            }
            2L -> { // FILE
                val fileFlags = r.readVint()
                val isDir = (fileFlags and 0x01L) != 0L
                val hasMtimeU32 = (fileFlags and 0x02L) != 0L
                val hasCrc = (fileFlags and 0x04L) != 0L
                val unknownSize = (fileFlags and 0x08L) != 0L

                val unpSizeRaw = r.readVint()
                val unpSize = if (unknownSize) -1L else unpSizeRaw
                val attr = r.readVint()
                var mtimeMs = if (hasMtimeU32) r.readU32() * 1000L else 0L
                val crc32 = if (hasCrc) r.readU32() else null

                val compInfo = r.readVint()
                val version = (compInfo and 0x3FL).toInt()
                val isSolid = (compInfo and 0x40L) != 0L
                val method = ((compInfo ushr 7) and 0x07L).toInt()
                val dictExp = ((compInfo ushr 10) and 0x1FL).toInt()
                val dictSize = if (isDir) {
                    0L
                } else if (version == 0) {
                    val exp = dictExp and 0x0F
                    RAR5_BASE_WINDOW shl exp
                } else {
                    val base = RAR5_BASE_WINDOW shl dictExp.coerceAtMost(30)
                    val frac = ((compInfo ushr 15) and 0x1FL)
                    base + (base / 32L) * frac
                }

                val hostOs = r.readVint().toInt()
                val nameLen = r.readVint()
                if (nameLen < 0L || nameLen > (hdrSize - r.pos).toLong()) {
                    throw RarCorruptException("Invalid RAR5 filename length")
                }
                val nameBytes = r.readBytes(nameLen.toInt())
                val name = String(nameBytes, Charsets.UTF_8).replace('\\', '/')

                var encrypted = false
                var hasBlake2 = false
                var isSymlink = false
                if (extraSize > 0L) {
                    val extraStart = hdrSize - extraSize.toInt()
                    if (extraStart < r.pos || extraStart > hdrSize) {
                        throw RarCorruptException("Invalid RAR5 extra area offset")
                    }
                    val er = ByteSliceReader(hdrBuf, extraStart, hdrSize)
                    while (er.remaining() > 0) {
                        val fieldSize = er.readVint()
                        if (fieldSize <= 0L || fieldSize > er.remaining().toLong()) break
                        val fieldEnd = er.pos + fieldSize.toInt()
                        val fieldType = er.readVint()
                        when (fieldType) {
                            1L -> encrypted = true // CRYPT
                            2L -> { // HASH
                                val hashType = er.readVint()
                                if (hashType == 0L) hasBlake2 = true
                            }
                            3L -> { // HTIME
                                val tFlags = er.readVint()
                                val isUnix = (tFlags and 0x01L) != 0L
                                if ((tFlags and 0x02L) != 0L) {
                                    mtimeMs = if (isUnix) {
                                        er.readU32() * 1000L
                                    } else {
                                        filetimeToEpochMs(er.readU64())
                                    }
                                }
                            }
                            5L -> { // REDIR (symlink, hardlink, junction, filecopy)
                                val redirType = er.readVint()
                                if (redirType != 0L) isSymlink = true
                            }
                        }
                        er.pos = fieldEnd
                    }
                }

                val entry = RarEntry(
                    name = name,
                    isDirectory = isDir,
                    isSymlink = isSymlink,
                    unpackedSize = unpSize,
                    packedSize = dataSize,
                    mtimeMs = mtimeMs,
                    crc32 = crc32,
                    hasBlake2 = hasBlake2,
                    solid = isSolid,
                    unpackVersion = version + 50,
                    method = method,
                    dictSize = dictSize,
                    encrypted = encrypted,
                    hostOs = hostOs,
                    attributes = attr,
                )
                RarParsedBlock.File(
                    RarBlockFileHeader(
                        entry = entry,
                        dataOffset = headerEndPos,
                        packedSize = dataSize,
                        splitBefore = splitBefore,
                        splitAfter = splitAfter,
                        partCrc32 = crc32,
                    ),
                    nextOffset = nextOffset,
                )
            }
            5L -> { // ENDARC
                val endFlags = r.readVint()
                val hasNext = (endFlags and 0x0001L) != 0L
                RarParsedBlock.EndArc(hasNextVolume = hasNext, nextOffset = nextOffset)
            }
            else -> {
                RarParsedBlock.Skip(nextOffset)
            }
        }
    }

    private fun decodeRar4Name(bytes: ByteArray, isUnicodeFlag: Boolean): String {
        if (bytes.isEmpty()) return ""
        val nulIdx = bytes.indexOf(0)
        if (isUnicodeFlag && nulIdx >= 0 && nulIdx + 1 < bytes.size) {
            // RAR4 special UTF-16 encoding after first NUL byte
            val ascii = bytes
            val sb = StringBuilder(bytes.size)
            var encPos = nulIdx + 1
            val highByte = bytes[encPos++].toInt() and 0xFF
            var flagByte = 0
            var flagBits = 0
            while (encPos < bytes.size && sb.length < bytes.size * 2) {
                if (flagBits == 0) {
                    flagByte = bytes[encPos++].toInt() and 0xFF
                    flagBits = 8
                }
                flagBits -= 2
                when ((flagByte ushr flagBits) and 3) {
                    0 -> {
                        if (encPos >= bytes.size) break
                        sb.append((bytes[encPos++].toInt() and 0xFF).toChar())
                    }
                    1 -> {
                        if (encPos >= bytes.size) break
                        val ch = (highByte shl 8) or (bytes[encPos++].toInt() and 0xFF)
                        sb.append(ch.toChar())
                    }
                    2 -> {
                        if (encPos + 1 >= bytes.size) break
                        val lo = bytes[encPos++].toInt() and 0xFF
                        val hi = bytes[encPos++].toInt() and 0xFF
                        sb.append(((hi shl 8) or lo).toChar())
                    }
                    3 -> {
                        if (encPos >= bytes.size) break
                        var len = bytes[encPos++].toInt() and 0xFF
                        val extra: Int
                        val hi: Int
                        if ((len and 0x80) != 0) {
                            if (encPos >= bytes.size) break
                            extra = bytes[encPos++].toInt() and 0xFF
                            hi = highByte
                        } else {
                            extra = 0
                            hi = 0
                        }
                        len = (len and 0x7F) + 2
                        for (k in 0 until len) {
                            val cp = sb.length
                            if (cp >= nulIdx) break
                            val lo = ((ascii[cp].toInt() and 0xFF) + extra) and 0xFF
                            sb.append(((hi shl 8) or lo).toChar())
                        }
                    }
                }
            }
            if (sb.isNotEmpty()) return sb.toString()
        }
        val clean = if (nulIdx >= 0) bytes.copyOfRange(0, nulIdx) else bytes
        if (isValidUtf8(clean)) return String(clean, Charsets.UTF_8)
        GB18030?.let { cs -> return String(clean, cs) }
        return String(clean, Charsets.ISO_8859_1)
    }

    private fun isValidUtf8(bytes: ByteArray): Boolean {
        var i = 0
        while (i < bytes.size) {
            val b = bytes[i].toInt() and 0xFF
            when {
                b <= 0x7F -> i++
                b in 0xC2..0xDF -> {
                    if (i + 1 >= bytes.size || (bytes[i + 1].toInt() and 0xC0) != 0x80) return false
                    i += 2
                }
                b in 0xE0..0xEF -> {
                    if (i + 2 >= bytes.size) return false
                    val b1 = bytes[i + 1].toInt() and 0xFF
                    val b2 = bytes[i + 2].toInt() and 0xFF
                    if ((b1 and 0xC0) != 0x80 || (b2 and 0xC0) != 0x80) return false
                    if (b == 0xE0 && b1 < 0xA0) return false
                    if (b == 0xED && b1 >= 0xA0) return false
                    i += 3
                }
                b in 0xF0..0xF4 -> {
                    if (i + 3 >= bytes.size) return false
                    val b1 = bytes[i + 1].toInt() and 0xFF
                    val b2 = bytes[i + 2].toInt() and 0xFF
                    val b3 = bytes[i + 3].toInt() and 0xFF
                    if ((b1 and 0xC0) != 0x80 || (b2 and 0xC0) != 0x80 || (b3 and 0xC0) != 0x80) return false
                    if (b == 0xF0 && b1 < 0x90) return false
                    if (b == 0xF4 && b1 >= 0x90) return false
                    i += 4
                }
                else -> return false
            }
        }
        return true
    }

    private fun parseRar4ExtTime(rest: ByteArray, start: Int, dosTime: Long, fallbackMs: Long): Long {
        if (start + 2 > rest.size) return fallbackMs
        val flags = u16(rest, start)
        val rMode = (flags ushr 12) and 0x0F
        if (rMode == 0) return fallbackMs
        var ms = fallbackMs
        if ((rMode and 0x08) != 0) {
            val count = rMode and 0x03
            var p = start + 2 + count
            // Extra bytes represent 100ns fractions, optional +1s bit in 0x04
            if ((rMode and 0x04) != 0 && p <= rest.size) {
                ms += 1000L
            }
        }
        return ms
    }

    private fun dosTimeToEpochMs(dos: Long): Long {
        val sec = ((dos and 0x1FL) * 2L).toInt()
        val min = ((dos ushr 5) and 0x3FL).toInt()
        val hour = ((dos ushr 11) and 0x1FL).toInt()
        val day = ((dos ushr 16) and 0x1FL).toInt().coerceIn(1, 31)
        val month = ((dos ushr 21) and 0x0FL).toInt().coerceIn(1, 12) - 1
        val year = ((dos ushr 25) and 0x7FL).toInt() + 1980
        val cal = Calendar.getInstance(TimeZone.getDefault())
        cal.set(year, month, day, hour, min, sec)
        cal.set(Calendar.MILLISECOND, 0)
        return cal.timeInMillis.coerceAtLeast(0L)
    }

    private fun filetimeToEpochMs(filetime: Long): Long {
        if (filetime <= FILETIME_EPOCH_DIFF_100NS) return 0L
        return (filetime - FILETIME_EPOCH_DIFF_100NS) / 10_000L
    }

    private fun readVintTracked(stream: RarVolumeStream): Pair<Long, ByteArray> {
        val raw = ByteArray(10)
        var value = 0L
        var shift = 0
        for (i in 0 until 10) {
            val b = stream.readByteOrEof()
            if (b < 0) throw RarCorruptException("Truncated RAR5 vint")
            raw[i] = b.toByte()
            value = value or ((b.toLong() and 0x7FL) shl shift)
            if ((b and 0x80) == 0) {
                return value to raw.copyOfRange(0, i + 1)
            }
            shift += 7
        }
        throw RarCorruptException("RAR5 vint too long")
    }

    private class ByteSliceReader(
        private val buf: ByteArray,
        var pos: Int = 0,
        private val end: Int = buf.size,
    ) {
        fun remaining(): Int = (end - pos).coerceAtLeast(0)

        fun readVint(): Long {
            var value = 0L
            var shift = 0
            for (i in 0 until 10) {
                if (pos >= end) throw RarCorruptException("Truncated RAR5 vint in header")
                val b = buf[pos++].toInt() and 0xFF
                value = value or ((b.toLong() and 0x7FL) shl shift)
                if ((b and 0x80) == 0) return value
                shift += 7
            }
            throw RarCorruptException("RAR5 vint too long in header")
        }

        fun readU32(): Long {
            if (pos + 4 > end) throw RarCorruptException("Truncated RAR5 u32")
            val v = u32(buf, pos)
            pos += 4
            return v
        }

        fun readU64(): Long {
            if (pos + 8 > end) throw RarCorruptException("Truncated RAR5 u64")
            val lo = u32(buf, pos)
            val hi = u32(buf, pos + 4)
            pos += 8
            return (hi shl 32) or lo
        }

        fun readBytes(n: Int): ByteArray {
            if (pos + n > end) throw RarCorruptException("Truncated RAR5 bytes")
            val out = buf.copyOfRange(pos, pos + n)
            pos += n
            return out
        }
    }

    private fun u16(buf: ByteArray, off: Int): Int =
        (buf[off].toInt() and 0xFF) or ((buf[off + 1].toInt() and 0xFF) shl 8)

    private fun u32(buf: ByteArray, off: Int): Long =
        ((buf[off].toLong() and 0xFFL) or
            ((buf[off + 1].toLong() and 0xFFL) shl 8) or
            ((buf[off + 2].toLong() and 0xFFL) shl 16) or
            ((buf[off + 3].toLong() and 0xFFL) shl 24))
}
