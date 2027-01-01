package com.minifile.explorer.core.ops.rar

import java.io.IOException

open class RarException(message: String, cause: Throwable? = null) : IOException(message, cause)

class RarEncryptedException(
    message: String = "Password-protected (encrypted) RAR archives are not supported",
) : RarException(message)

class RarUnsupportedException(message: String) : RarException(message)

class RarCorruptException(message: String, cause: Throwable? = null) : RarException(message, cause)

class RarMissingVolumeException(val volumeName: String) :
    RarException("Missing RAR volume: $volumeName")

class RarCrcException(val entryName: String) :
    RarException("CRC mismatch while extracting $entryName")
