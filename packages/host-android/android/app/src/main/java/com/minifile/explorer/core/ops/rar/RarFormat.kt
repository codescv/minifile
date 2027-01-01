// Decoding algorithm derived from libarchive (https://github.com/libarchive/libarchive), BSD-2-Clause. See THIRD_PARTY_NOTICES.md.
package com.minifile.explorer.core.ops.rar

object RarFormat {
    const val UNKNOWN = 0
    const val RAR4 = 4
    const val RAR5 = 5

    private val SIG_RAR4 = byteArrayOf(0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00)
    private val SIG_RAR5 = byteArrayOf(0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00)

    const val RAR4_SIG_LEN = 7
    const val RAR5_SIG_LEN = 8

    fun detect(head: ByteArray, length: Int = head.size): Int {
        if (length >= RAR5_SIG_LEN) {
            var match5 = true
            for (i in 0 until RAR5_SIG_LEN) {
                if (head[i] != SIG_RAR5[i]) {
                    match5 = false
                    break
                }
            }
            if (match5) return RAR5
        }
        if (length >= RAR4_SIG_LEN) {
            var match4 = true
            for (i in 0 until RAR4_SIG_LEN) {
                if (head[i] != SIG_RAR4[i]) {
                    match4 = false
                    break
                }
            }
            if (match4) return RAR4
        }
        return UNKNOWN
    }
}

object RarVolumeNaming {
    private val NEW_STYLE_REGEX = Regex("""^(.*\.part)(\d+)(\.rar)$""", RegexOption.IGNORE_CASE)
    private val OLD_EXT_REGEX = Regex("""^(.*)\.([r-z])(\d\d)$""", RegexOption.IGNORE_CASE)
    private val RAR_EXT_REGEX = Regex("""^(.*)\.rar$""", RegexOption.IGNORE_CASE)

    fun isNewStyle(name: String): Boolean = NEW_STYLE_REGEX.matches(name)

    fun parsePartNumber(name: String): Int? {
        val m = NEW_STYLE_REGEX.matchEntire(name) ?: return null
        return m.groupValues[2].toIntOrNull()
    }

    /**
     * Given any opened volume filename, returns the expected name of the first volume
     * (preserving digit width for new-style `.partNN.rar` naming).
     */
    fun firstVolumeName(openedName: String): String {
        NEW_STYLE_REGEX.matchEntire(openedName)?.let { m ->
            val prefix = m.groupValues[1]
            val digits = m.groupValues[2]
            val ext = m.groupValues[3]
            val one = "1".padStart(digits.length, '0')
            return "$prefix$one$ext"
        }
        OLD_EXT_REGEX.matchEntire(openedName)?.let { m ->
            val base = m.groupValues[1]
            val extLetter = m.groupValues[2][0]
            val rarExt = if (extLetter.isUpperCase()) ".RAR" else ".rar"
            return "$base$rarExt"
        }
        return openedName
    }

    /**
     * Computes the volume filename at 0-based [index] given [firstName].
     * - New style: `foo.part01.rar` (idx 0), `foo.part02.rar` (idx 1), preserving digit width.
     * - Old style: `foo.rar` (idx 0), `foo.r00` (idx 1), ..., `foo.r99` (idx 100), `foo.s00` (idx 101)...
     */
    fun volumeName(firstName: String, index: Int, newStyle: Boolean): String {
        require(index >= 0) { "Volume index must be non-negative: $index" }
        if (newStyle) {
            val m = NEW_STYLE_REGEX.matchEntire(firstName)
            if (m != null) {
                val prefix = m.groupValues[1]
                val width = m.groupValues[2].length
                val ext = m.groupValues[3]
                val numStr = (index + 1).toString().padStart(width, '0')
                return "$prefix$numStr$ext"
            }
            val rarMatch = RAR_EXT_REGEX.matchEntire(firstName)
            if (rarMatch != null) {
                val base = rarMatch.groupValues[1]
                val ext = if (firstName.endsWith(".RAR")) ".RAR" else ".rar"
                val numStr = (index + 1).toString()
                return "$base.part$numStr$ext"
            }
            return "$firstName.part${index + 1}.rar"
        }

        if (index == 0) return firstName
        val base = RAR_EXT_REGEX.matchEntire(firstName)?.groupValues?.get(1) ?: firstName
        val upper = firstName.endsWith(".RAR")
        val sub = index - 1
        val letterOffset = sub / 100
        val num = sub % 100
        val letter = if (letterOffset < 9) {
            ((if (upper) 'R' else 'r').code + letterOffset).toChar()
        } else {
            ((if (upper) 'A' else 'a').code + ((letterOffset - 9) % 26)).toChar()
        }
        return "$base.$letter${num.toString().padStart(2, '0')}"
    }
}
