package com.minifile.explorer.core.ops.rar

internal object RarCrc32 {
    private val table = IntArray(256) { i ->
        var c = i
        repeat(8) {
            c = if ((c and 1) != 0) (0xEDB88320.toInt() xor (c ushr 1)) else (c ushr 1)
        }
        c
    }

    fun update(crc: Int, data: ByteArray, offset: Int = 0, length: Int = data.size - offset): Int {
        var c = crc.inv()
        val end = offset + length
        var i = offset
        while (i < end) {
            c = table[(c xor (data[i].toInt() and 0xFF)) and 0xFF] xor (c ushr 8)
            i++
        }
        return c.inv()
    }

    fun compute(data: ByteArray, offset: Int = 0, length: Int = data.size - offset): Long =
        update(0, data, offset, length).toLong() and 0xFFFFFFFFL
}
