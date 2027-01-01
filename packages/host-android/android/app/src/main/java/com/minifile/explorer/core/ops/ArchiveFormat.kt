package com.minifile.explorer.core.ops

import com.minifile.explorer.core.ops.rar.RarFormat
import com.minifile.explorer.core.vfs.FileSystem
import com.minifile.explorer.core.vfs.VfsPath

enum class ArchiveFormat {
    ZIP,
    RAR,
    UNKNOWN,
    ;

    companion object {
        fun detect(head: ByteArray, length: Int = head.size): ArchiveFormat {
            if (RarFormat.detect(head, length) != RarFormat.UNKNOWN) return RAR
            if (length >= 4 &&
                head[0] == 0x50.toByte() &&
                head[1] == 0x4B.toByte() &&
                (
                    (head[2] == 0x03.toByte() && head[3] == 0x04.toByte()) ||
                        (head[2] == 0x05.toByte() && head[3] == 0x06.toByte()) ||
                        (head[2] == 0x07.toByte() && head[3] == 0x08.toByte())
                    )
            ) {
                return ZIP
            }
            return UNKNOWN
        }

        suspend fun sniff(fs: FileSystem, path: VfsPath): ArchiveFormat {
            val head = ByteArray(8)
            val got = fs.openInput(path, 0L).use { input ->
                var total = 0
                while (total < head.size) {
                    val n = input.read(head, total, head.size - total)
                    if (n <= 0) break
                    total += n
                }
                total
            }
            return detect(head, got)
        }
    }
}
