package com.minifile.explorer.bridge

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.util.Locale

/**
 * Pure-JVM & Android API 26+ path confinement guard for MiniFile Capacitor 8 host:
 * - Guards WebView & ServiceWorker local requests (`https://localhost/...`):
 *   - Rejects path traversal (`..`, `\`, NUL, CR/LF) in raw, decoded, and leniently decoded paths.
 *   - Blocks `native-bridge.js` by last path segment (case-insensitive).
 *   - Unconditionally blocks `/_capacitor_file_` and `/_capacitor_content_` in WebView/SW
 *     (all user media/files MUST flow through AES-256-GCM sealed `/_minifile_stream_/` tokens).
 *   - Confines OTA bundle requests strictly inside canonical `activeOtaDir` with no symlink escape.
 * - Guards `/_minifile_stream_/` local file opens via canonical symlink-resolved denylist blocking
 *   app private directories (`filesDir/vibe_ota`, `shared_prefs`, `cacheDir/updates`, `filesDir/diag`,
 *   `databases`, `code_cache`, `no_backup`).
 */
object MiniFileFileAccessGuard {
    const val STREAM_PREFIX = "/_minifile_stream_/"
    const val CAPACITOR_FILE_PREFIX = "/_capacitor_file_"
    const val CAPACITOR_CONTENT_PREFIX = "/_capacitor_content_"
    const val VIBE_OTA_DIR_NAME = "vibe_ota"
    const val EXPORT_SCRATCH_DIR_NAME = "export_scratch"
    private const val NATIVE_BRIDGE_ASSET = "native-bridge.js"
    private const val MAX_SYMLINK_HOPS = 40

    fun isStreamRequestPath(encodedPath: String?, decodedPath: String?): Boolean {
        val raw = encodedPath ?: ""
        val dec = decodedPath ?: ""
        val len = lenientPercentDecode(raw)
        return raw.startsWith(STREAM_PREFIX) ||
            dec.startsWith(STREAM_PREFIX) ||
            len.startsWith(STREAM_PREFIX)
    }

    /**
     * Validates a local WebView request path (`https://localhost/...`) before it reaches
     * Capacitor's `WebViewLocalServer`.
     */
    fun isAllowedWebViewLocalPath(
        encodedPath: String?,
        decodedPath: String?,
        activeOtaDir: File?,
    ): Boolean {
        if (encodedPath.isNullOrEmpty() && decodedPath.isNullOrEmpty()) {
            return true
        }
        val raw = encodedPath ?: decodedPath ?: ""
        val decoded = decodedPath ?: lenientPercentDecode(raw)
        val lenientRaw = lenientPercentDecode(raw)

        if (hasUnsafePathSyntax(raw) || hasUnsafePathSyntax(decoded) || hasUnsafePathSyntax(lenientRaw)) {
            return false
        }
        if (isNativeBridgeAssetPath(decoded) || isNativeBridgeAssetPath(lenientRaw)) {
            return false
        }

        val rawLower = raw.lowercase(Locale.ROOT)
        val decodedLower = decoded.lowercase(Locale.ROOT)
        val lenientLower = lenientRaw.lowercase(Locale.ROOT)

        if (rawLower.contains(CAPACITOR_FILE_PREFIX) ||
            decodedLower.contains(CAPACITOR_FILE_PREFIX) ||
            lenientLower.contains(CAPACITOR_FILE_PREFIX)
        ) {
            return false
        }
        if (rawLower.contains(CAPACITOR_CONTENT_PREFIX) ||
            decodedLower.contains(CAPACITOR_CONTENT_PREFIX) ||
            lenientLower.contains(CAPACITOR_CONTENT_PREFIX)
        ) {
            return false
        }

        if (activeOtaDir != null) {
            val canonicalOta = canonicalizeFile(activeOtaDir) ?: return false
            val rel = stripLeadingSlashes(decoded)
            if (rel.isNotEmpty()) {
                val rawCandidate = File(canonicalOta, rel)
                val canonicalCandidate = canonicalizeFile(rawCandidate) ?: return false
                if (!isEqualOrDescendant(canonicalCandidate, canonicalOta, caseInsensitive = false)) {
                    return false
                }
                if (containsSymlinkBeneath(rawCandidate, activeOtaDir, canonicalOta)) {
                    return false
                }
            }
        }
        return true
    }

    /**
     * Validates a ServiceWorker request path on `https://localhost/...`.
     * Always blocks `/_minifile_stream_/`, `/_capacitor_file_/`, `/_capacitor_content_/`, and
     * `native-bridge.js` so Service Workers can never bypass `MainActivity` guards.
     */
    fun isAllowedServiceWorkerPath(
        encodedPath: String?,
        decodedPath: String?,
        activeOtaDir: File?,
    ): Boolean {
        if (isStreamRequestPath(encodedPath, decodedPath)) {
            return false
        }
        return isAllowedWebViewLocalPath(encodedPath, decodedPath, activeOtaDir)
    }

    /**
     * Returns `true` ONLY when [target] resolves to a strict descendant inside canonical
     * `<cacheDir>/export_scratch` with no symlink escapes beneath `export_scratch`.
     */
    fun isAllowedExportScratchPath(target: File, cacheDir: File?): Boolean {
        if (cacheDir == null) return false
        val scratchRoot = File(cacheDir, EXPORT_SCRATCH_DIR_NAME)
        val canonicalRoot = canonicalizeFile(scratchRoot) ?: return false
        val canonicalTarget = canonicalizeFile(target) ?: return false
        if (canonicalTarget.path.equals(canonicalRoot.path, ignoreCase = true)) {
            return false
        }
        if (!isEqualOrDescendant(canonicalTarget, canonicalRoot, caseInsensitive = true)) {
            return false
        }
        return !containsSymlinkBeneath(target, scratchRoot, canonicalRoot)
    }

    /**
     * Strict confinement check for `scratchDir` cleanup (P1-23):
     * permits deleting ONLY a strict descendant directory inside canonical `<cacheDir>/export_scratch`
     * with no symlinks, preventing arbitrary directory deletion from caller-supplied `scratchDir`.
     */
    fun isAllowedScratchCleanupDir(target: File, cacheDir: File?): Boolean =
        isAllowedExportScratchPath(target, cacheDir)

    /**
     * Enforces canonical symlink-resolved private-directory jail for local file access & mutations (P1-23).
     *
     * Unconditionally blocks:
     * 1. `appDataDir`, `filesDir`, `cacheDir`, and all private subdirectories (`vibe_ota`, `shared_prefs`,
     *    `databases`, `code_cache`, `no_backup`, `diag`, `gallery`, `updates`, `diag_export`, `feedback`),
     *    including any symlink resolving into them (with an explicit opt-in exception ONLY for strict
     *    descendants of `<cacheDir>/export_scratch` when [allowExportScratch] is `true`).
     * 2. When [blockPrivateAncestors] is `true` (default): ANY ancestor directory containing private app
     *    data (e.g., `appDataDir`, `filesDir.parentFile`, `/data/user/0`, `/data/data`, `/data`, `/`) so
     *    copy/move/zip/delete/send can never exfiltrate or destroy private app directories via a parent path.
     */
    fun isBlockedPrivateLocalFile(
        target: File,
        appDataDir: File?,
        filesDir: File?,
        cacheDir: File?,
        allowExportScratch: Boolean = false,
        blockPrivateAncestors: Boolean = true,
    ): Boolean {
        val canonicalTarget = canonicalizeFile(target) ?: return true

        // Opt-in exception ONLY for verified strict descendants inside <cacheDir>/export_scratch
        if (allowExportScratch && isAllowedExportScratchPath(target, cacheDir)) {
            return false
        }

        val privateRoots = ArrayList<File>(14)

        if (appDataDir != null) {
            canonicalizeFile(appDataDir)?.let(privateRoots::add)
            canonicalizeFile(File(appDataDir, "shared_prefs"))?.let(privateRoots::add)
            canonicalizeFile(File(appDataDir, "databases"))?.let(privateRoots::add)
            canonicalizeFile(File(appDataDir, "code_cache"))?.let(privateRoots::add)
            canonicalizeFile(File(appDataDir, "no_backup"))?.let(privateRoots::add)
            canonicalizeFile(File(appDataDir, "files/$VIBE_OTA_DIR_NAME"))?.let(privateRoots::add)
        }
        if (filesDir != null) {
            canonicalizeFile(filesDir)?.let(privateRoots::add)
            canonicalizeFile(File(filesDir, VIBE_OTA_DIR_NAME))?.let(privateRoots::add)
            canonicalizeFile(File(filesDir, "diag"))?.let(privateRoots::add)
            canonicalizeFile(File(filesDir, "gallery"))?.let(privateRoots::add)
            filesDir.parentFile?.let { parent ->
                canonicalizeFile(parent)?.let(privateRoots::add)
                canonicalizeFile(File(parent, "shared_prefs"))?.let(privateRoots::add)
                canonicalizeFile(File(parent, "databases"))?.let(privateRoots::add)
                canonicalizeFile(File(parent, "code_cache"))?.let(privateRoots::add)
                canonicalizeFile(File(parent, "no_backup"))?.let(privateRoots::add)
            }
        }
        if (cacheDir != null) {
            canonicalizeFile(cacheDir)?.let(privateRoots::add)
            canonicalizeFile(File(cacheDir, "updates"))?.let(privateRoots::add)
            canonicalizeFile(File(cacheDir, "diag_export"))?.let(privateRoots::add)
            canonicalizeFile(File(cacheDir, "feedback"))?.let(privateRoots::add)
        }

        for (blocked in privateRoots) {
            // 1. Target is inside or equal to a private root
            if (isEqualOrDescendant(canonicalTarget, blocked, caseInsensitive = true)) {
                return true
            }
            // 2. Target is an ancestor containing a private root (e.g. /data/user/0, /data, /)
            if (blockPrivateAncestors && isEqualOrDescendant(blocked, canonicalTarget, caseInsensitive = true)) {
                return true
            }
        }
        return false
    }

    fun hasUnsafePathSyntax(path: String): Boolean {
        if (path.indexOf('\u0000') >= 0 || path.indexOf('\r') >= 0 || path.indexOf('\n') >= 0) {
            return true
        }
        if (path.indexOf('\\') >= 0) {
            return true
        }
        val segments = path.split('/')
        for (seg in segments) {
            if (seg == "..") return true
        }
        return false
    }

    fun lenientPercentDecode(value: String?): String {
        if (value == null || value.indexOf('%') < 0) return value ?: ""
        val bytes = value.toByteArray(StandardCharsets.UTF_8)
        val out = ByteArrayOutputStream(bytes.size)
        var i = 0
        while (i < bytes.size) {
            if (bytes[i] == '%'.code.toByte() && i + 2 < bytes.size) {
                val hi = hexDigit(bytes[i + 1])
                val lo = hexDigit(bytes[i + 2])
                if (hi >= 0 && lo >= 0) {
                    out.write((hi shl 4) or lo)
                    i += 3
                    continue
                }
            }
            out.write(bytes[i].toInt())
            i++
        }
        return String(out.toByteArray(), StandardCharsets.UTF_8)
    }

    fun canonicalizeFile(input: File?): File? {
        if (input == null) return null
        var current = normalizeLexical(input.absoluteFile)
        val trailing = ArrayList<String>()
        var hops = 0

        while (true) {
            if (isSymbolicLink(current)) {
                hops++
                if (hops > MAX_SYMLINK_HOPS) return null
                val linkDest = readSymbolicLink(current) ?: return null
                val parent = current.parentFile
                val resolvedParent = if (parent != null && parent.exists() && !isSymbolicLink(parent)) {
                    runCatching { parent.canonicalFile }.getOrDefault(parent)
                } else {
                    parent
                }
                var target = if (linkDest.startsWith(File.separator) || resolvedParent == null) {
                    File(linkDest)
                } else {
                    File(resolvedParent, linkDest)
                }
                for (i in trailing.lastIndex downTo 0) {
                    target = File(target, trailing[i])
                }
                current = normalizeLexical(target.absoluteFile)
                trailing.clear()
                continue
            }
            if (current.exists()) {
                return try {
                    var result = current.canonicalFile
                    for (i in trailing.lastIndex downTo 0) {
                        result = File(result, trailing[i])
                    }
                    normalizeLexical(result)
                } catch (_: IOException) {
                    null
                }
            }
            val parent = current.parentFile
            val name = current.name
            if (parent == null || name.isEmpty() || parent == current) {
                var result = current
                for (i in trailing.lastIndex downTo 0) {
                    result = File(result, trailing[i])
                }
                return normalizeLexical(result)
            }
            trailing.add(name)
            current = parent
        }
    }

    fun isEqualOrDescendant(target: File, root: File, caseInsensitive: Boolean): Boolean {
        var p = stripTrailingSeparator(target.path)
        var r = stripTrailingSeparator(root.path)
        if (caseInsensitive) {
            p = p.lowercase(Locale.ROOT)
            r = r.lowercase(Locale.ROOT)
        }
        if (p == r) return true
        if (r == File.separator) return p.startsWith(File.separator)
        return p.startsWith(r + File.separator)
    }

    fun containsSymlinkBeneath(rawCandidate: File, baseDir: File, baseCanonical: File): Boolean {
        val baseRawNorm = normalizeLexical(baseDir.absoluteFile)
        var current = normalizeLexical(rawCandidate.absoluteFile)
        while (true) {
            if (current == baseRawNorm || current == baseCanonical) return false
            if (isSymbolicLink(current)) return true
            if (current.exists()) {
                try {
                    if (current.canonicalFile == baseCanonical) return false
                } catch (_: IOException) {
                    return true
                }
            }
            val parent = current.parentFile
            if (parent == null || parent == current) return true
            current = parent
        }
    }

    fun isSymbolicLink(file: File?): Boolean {
        if (file == null) return false
        return try {
            Files.isSymbolicLink(file.toPath())
        } catch (_: Exception) {
            true
        }
    }

    private fun readSymbolicLink(file: File?): String? {
        if (file == null) return null
        return try {
            Files.readSymbolicLink(file.toPath())?.toString()
        } catch (_: Exception) {
            null
        }
    }

    private fun isNativeBridgeAssetPath(path: String): Boolean {
        val trimmed = stripTrailingSeparator(path)
        val slash = trimmed.lastIndexOf('/')
        val lastSegment = if (slash >= 0) trimmed.substring(slash + 1) else trimmed
        return NATIVE_BRIDGE_ASSET.equals(lastSegment, ignoreCase = true)
    }

    private fun hexDigit(b: Byte): Int = when (b.toInt().toChar()) {
        in '0'..'9' -> b.toInt() - '0'.code
        in 'a'..'f' -> b.toInt() - 'a'.code + 10
        in 'A'..'F' -> b.toInt() - 'A'.code + 10
        else -> -1
    }

    private fun normalizeLexical(file: File): File {
        val path = file.path
        val abs = path.startsWith("/")
        val rawParts = path.split('/')
        val stack = ArrayList<String>(rawParts.size)
        for (part in rawParts) {
            if (part.isEmpty() || part == ".") continue
            if (part == "..") {
                if (stack.isNotEmpty() && stack.last() != "..") {
                    stack.removeAt(stack.lastIndex)
                } else if (!abs) {
                    stack.add("..")
                }
            } else {
                stack.add(part)
            }
        }
        val sb = StringBuilder()
        if (abs) sb.append('/')
        for (i in stack.indices) {
            if (i > 0) sb.append('/')
            sb.append(stack[i])
        }
        return File(if (sb.isEmpty()) (if (abs) "/" else ".") else sb.toString())
    }

    private fun stripLeadingSlashes(value: String): String {
        var i = 0
        while (i < value.length && value[i] == '/') i++
        return value.substring(i)
    }

    private fun stripTrailingSeparator(path: String): String {
        var s = path
        while (s.length > 1 && s.endsWith(File.separator)) {
            s = s.substring(0, s.length - 1)
        }
        return s
    }
}
