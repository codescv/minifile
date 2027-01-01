package com.minifile.explorer.core.ops.rar

data class RarEntry(
    val name: String,
    val isDirectory: Boolean,
    val isSymlink: Boolean,
    val unpackedSize: Long,
    val packedSize: Long,
    val mtimeMs: Long,
    val crc32: Long?,
    val hasBlake2: Boolean,
    val solid: Boolean,
    val unpackVersion: Int,
    val method: Int,
    val dictSize: Long,
    val encrypted: Boolean,
    val hostOs: Int,
    val attributes: Long,
)
