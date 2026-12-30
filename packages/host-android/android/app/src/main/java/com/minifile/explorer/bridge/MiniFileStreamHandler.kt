package com.minifile.explorer.bridge

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import com.minifile.explorer.core.gallery.MediaExtensionRegistry
import com.minifile.explorer.core.gallery.MediaItem
import com.minifile.explorer.core.gallery.MediaKind
import com.minifile.explorer.core.icloud.ICLOUD_USER_AGENT
import com.minifile.explorer.core.ops.TextFileCodec
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.di.AppContainer
import kotlinx.coroutines.runBlocking
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.charset.Charset
import java.nio.charset.StandardCharsets
import java.nio.file.StandardOpenOption
import java.security.SecureRandom
import java.util.Base64
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap

data class PdfPageMetric(
    val index: Int,
    val widthPt: Double,
    val heightPt: Double,
)

data class PdfOpenedSession(
    val sessionId: String,
    val pageCount: Int,
    val pages: List<PdfPageMetric>,
)

/**
 * Thread-safe mutex-guarded registry of open Android `PdfRenderer` sessions, keyed by
 * 128-bit CSPRNG base64url session IDs.
 */
class PdfSessionRegistry(
    private val cacheDir: File,
) {
    private class OpenPdf(
        val pfd: ParcelFileDescriptor,
        val renderer: PdfRenderer,
        val tempFile: File?,
        val renderLock: Any = Any(),
    ) : Closeable {
        override fun close() {
            synchronized(renderLock) {
                runCatching { renderer.close() }
                runCatching { pfd.close() }
                tempFile?.let { runCatching { it.delete() } }
            }
        }
    }

    private val sessions = ConcurrentHashMap<String, OpenPdf>()
    private val random = SecureRandom()

    fun openLocal(file: File, tempFile: File? = null): PdfOpenedSession {
        val pfd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
        val renderer = try {
            PdfRenderer(pfd)
        } catch (t: Throwable) {
            runCatching { pfd.close() }
            tempFile?.let { runCatching { it.delete() } }
            throw t
        }
        return registerRenderer(pfd, renderer, tempFile)
    }

    fun openPfd(pfd: ParcelFileDescriptor): PdfOpenedSession {
        val renderer = try {
            PdfRenderer(pfd)
        } catch (t: Throwable) {
            runCatching { pfd.close() }
            throw t
        }
        return registerRenderer(pfd, renderer, null)
    }

    private fun registerRenderer(
        pfd: ParcelFileDescriptor,
        renderer: PdfRenderer,
        tempFile: File?,
    ): PdfOpenedSession {
        val idBytes = ByteArray(18)
        random.nextBytes(idBytes)
        val sessionId = Base64.getUrlEncoder().withoutPadding().encodeToString(idBytes)

        val pages = ArrayList<PdfPageMetric>(renderer.pageCount)
        for (i in 0 until renderer.pageCount) {
            renderer.openPage(i).use { page ->
                pages.add(PdfPageMetric(index = i, widthPt = page.width.toDouble(), heightPt = page.height.toDouble()))
            }
        }
        sessions[sessionId] = OpenPdf(pfd = pfd, renderer = renderer, tempFile = tempFile)
        return PdfOpenedSession(sessionId = sessionId, pageCount = renderer.pageCount, pages = pages)
    }

    fun renderPagePng(sessionId: String, pageIndex: Int, widthPx: Int): ByteArray? {
        val open = sessions[sessionId] ?: return null
        val clampedW = widthPx.coerceIn(128, 3072)
        synchronized(open.renderLock) {
            if (pageIndex !in 0 until open.renderer.pageCount) return null
            open.renderer.openPage(pageIndex).use { page ->
                val ratio = page.height.toFloat() / page.width.coerceAtLeast(1).toFloat()
                val targetH = (clampedW * ratio).toInt().coerceIn(64, 4096)
                val bmp = Bitmap.createBitmap(clampedW, targetH, Bitmap.Config.ARGB_8888)
                try {
                    val canvas = Canvas(bmp)
                    canvas.drawColor(Color.WHITE)
                    page.render(bmp, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    val baos = ByteArrayOutputStream()
                    bmp.compress(Bitmap.CompressFormat.PNG, 100, baos)
                    return baos.toByteArray()
                } finally {
                    bmp.recycle()
                }
            }
        }
    }

    fun close(sessionId: String) {
        sessions.remove(sessionId)?.close()
    }

    fun closeAll() {
        val keys = sessions.keys.toList()
        for (k in keys) {
            sessions.remove(k)?.close()
        }
    }

    fun createTempPdfFile(): File {
        val dir = File(cacheDir, "pdf_tmp").apply { mkdirs() }
        return File(dir, "pdf_${System.nanoTime()}.pdf")
    }
}

/**
 * Same-origin `/_minifile_stream_/` WebView request handler implementing R2-2 (Mode A/B/C Android
 * Range matrix) and R2-3 (AES-256-GCM sealed opaque stream tokens).
 *
 * Security invariants:
 * - Strict `GET`/`HEAD` only (`405 Method Not Allowed` otherwise).
 * - Never sets `Access-Control-Allow-Origin: *`.
 * - Sets `X-Content-Type-Options: nosniff` on all responses and `Content-Security-Policy: sandbox`
 *   on `/image/`, `/media/`, `/text/`.
 * - Enforces canonical symlink jail via [MiniFileFileAccessGuard.isBlockedPrivateLocalFile].
 * - iCloud CDN Range proxy sends ONLY `Range` + `User-Agent: ICLOUD_USER_AGENT` and ZERO cookies (B7).
 */
class MiniFileStreamHandler(
    private val context: Context,
    private val container: AppContainer,
) {
    enum class RequestMode {
        MODE_A_RANGE_HEADER,
        MODE_B_QUERY_SLICE,
        MODE_C_FULL,
    }

    data class ByteRange(
        val kind: Int,
        val start: Long,
        val end: Long,
    ) {
        fun length(): Long = if (end >= start) (end - start + 1L) else 0L

        companion object {
            const val KIND_FULL = 0
            const val KIND_PARTIAL = 1
            const val KIND_UNSATISFIABLE = 2

            fun full(fileSize: Long): ByteRange =
                ByteRange(KIND_FULL, 0L, if (fileSize > 0L) fileSize - 1L else -1L)

            fun partial(start: Long, end: Long): ByteRange =
                ByteRange(KIND_PARTIAL, start, end)

            fun unsatisfiable(): ByteRange =
                ByteRange(KIND_UNSATISFIABLE, 0L, -1L)
        }
    }

    data class StreamHttpResponse(
        val status: Int,
        val reason: String,
        val mimeType: String,
        val encoding: String?,
        val headers: Map<String, String>,
        val body: InputStream,
    ) {
        fun toWebResourceResponse(): WebResourceResponse =
            WebResourceResponse(mimeType, encoding, status, reason, headers, body)
    }

    fun handleRequest(request: WebResourceRequest?): WebResourceResponse? {
        if (request == null || request.url == null) return null
        val url = request.url
        val encodedPath = url.encodedPath
        val decodedPath = url.path
        if (!MiniFileFileAccessGuard.isStreamRequestPath(encodedPath, decodedPath)) {
            return null
        }
        val method = request.method?.uppercase(Locale.ROOT) ?: "GET"
        val rangeHeader = findHeaderCaseInsensitive(request.requestHeaders, "Range")
        val resp = dispatch(
            method = method,
            encodedPath = encodedPath,
            decodedPath = decodedPath,
            rangeHeader = rangeHeader,
            queryLookup = { key -> runCatching { url.getQueryParameter(key) }.getOrNull() },
        )
        return resp.toWebResourceResponse()
    }

    internal fun dispatch(
        method: String,
        encodedPath: String?,
        decodedPath: String?,
        rangeHeader: String?,
        queryLookup: (String) -> String?,
    ): StreamHttpResponse {
        val upperMethod = method.uppercase(Locale.ROOT)
        if (upperMethod != "GET" && upperMethod != "HEAD") {
            return StreamHttpResponse(
                status = 405,
                reason = "Method Not Allowed",
                mimeType = "text/plain",
                encoding = "UTF-8",
                headers = mapOf(
                    "Allow" to "GET, HEAD",
                    "Cache-Control" to "no-store",
                    "X-Content-Type-Options" to "nosniff",
                ),
                body = ByteArrayInputStream("Method Not Allowed".toByteArray(StandardCharsets.UTF_8)),
            )
        }

        val rawSub = when {
            encodedPath != null && encodedPath.startsWith(MiniFileFileAccessGuard.STREAM_PREFIX) ->
                encodedPath.substring(MiniFileFileAccessGuard.STREAM_PREFIX.length)
            decodedPath != null && decodedPath.startsWith(MiniFileFileAccessGuard.STREAM_PREFIX) ->
                decodedPath.substring(MiniFileFileAccessGuard.STREAM_PREFIX.length)
            else -> return errorResponse(403, "Forbidden", "Forbidden")
        }
        if (MiniFileFileAccessGuard.hasUnsafePathSyntax(rawSub) ||
            MiniFileFileAccessGuard.hasUnsafePathSyntax(MiniFileFileAccessGuard.lenientPercentDecode(rawSub))
        ) {
            return errorResponse(403, "Forbidden", "Forbidden")
        }

        val segments = rawSub.split('/').filter { it.isNotEmpty() }
        if (segments.isEmpty()) {
            return errorResponse(404, "Not Found", "Not Found")
        }

        return when (segments[0]) {
            "thumb" -> handleThumb(upperMethod, segments.getOrNull(1), queryLookup)
            "image" -> handleImage(upperMethod, segments.getOrNull(1), queryLookup)
            "media" -> handleMedia(upperMethod, segments.getOrNull(1), rangeHeader, queryLookup)
            "pdf" -> handlePdf(upperMethod, segments, queryLookup)
            "text" -> handleText(upperMethod, segments.getOrNull(1), queryLookup)
            "probe_5g" -> handleProbe5g(upperMethod, rangeHeader, queryLookup)
            else -> errorResponse(404, "Not Found", "Unknown stream route")
        }
    }

    private fun handleThumb(
        method: String,
        token: String?,
        queryLookup: (String) -> String?,
    ): StreamHttpResponse {
        val payload = container.streamToken.open(token, StreamTokenKind.THUMB)
            ?: return errorResponse(403, "Forbidden", "Invalid thumb token")
        val vfsPath = runCatching { VfsPath.parse(payload.canonicalPath) }.getOrNull()
            ?: return errorResponse(400, "Bad Request", "Malformed path")
        if (!validateVfsPathAllowed(vfsPath)) {
            return errorResponse(403, "Forbidden", "Blocked private path")
        }
        val px = (queryLookup("px")?.toIntOrNull() ?: 256).coerceIn(64, 512)
        val headers = linkedMapOf(
            "Cache-Control" to "private, max-age=60",
            "X-Content-Type-Options" to "nosniff",
        )
        if (method == "HEAD") {
            return StreamHttpResponse(200, "OK", "image/jpeg", null, headers, ByteArrayInputStream(ByteArray(0)))
        }
        val kind = MediaExtensionRegistry.classify(vfsPath.displayName) ?: MediaKind.IMAGE
        val stat = runBlocking { runCatching { container.fileSystem.stat(vfsPath) }.getOrNull() }
        val modMs = stat?.lastModified ?: payload.mtimeMs
        val mediaItem = MediaItem(
            path = vfsPath,
            name = vfsPath.displayName,
            kind = kind,
            mime = stat?.resolvedMimeType ?: PathUtils.guessMimeType(vfsPath.displayName),
            sizeBytes = stat?.size ?: 0L,
            bestDateMs = modMs,
            modifiedMs = modMs,
        )
        val bmp = runBlocking { runCatching { container.galleryThumbnailCache.loadThumbnail(mediaItem, px) }.getOrNull() }
            ?: return errorResponse(404, "Not Found", "Thumbnail unavailable")
        val bytes = ByteArrayOutputStream().use { out ->
            bmp.compress(Bitmap.CompressFormat.JPEG, 82, out)
            out.toByteArray()
        }
        headers["Content-Length"] = bytes.size.toString()
        return StreamHttpResponse(200, "OK", "image/jpeg", null, headers, ByteArrayInputStream(bytes))
    }

    private fun handleImage(
        method: String,
        token: String?,
        queryLookup: (String) -> String?,
    ): StreamHttpResponse {
        val payload = container.streamToken.open(token, StreamTokenKind.IMAGE)
            ?: return errorResponse(403, "Forbidden", "Invalid image token")
        val vfsPath = runCatching { VfsPath.parse(payload.canonicalPath) }.getOrNull()
            ?: return errorResponse(400, "Bad Request", "Malformed path")
        if (!validateVfsPathAllowed(vfsPath)) {
            return errorResponse(403, "Forbidden", "Blocked private path")
        }
        val maxPx = (queryLookup("maxPx")?.toIntOrNull() ?: 2048).coerceIn(512, 4096)
        val headers = linkedMapOf(
            "Cache-Control" to "no-store",
            "X-Content-Type-Options" to "nosniff",
            "Content-Security-Policy" to "sandbox",
        )
        if (method == "HEAD") {
            return StreamHttpResponse(200, "OK", "image/jpeg", null, headers, ByteArrayInputStream(ByteArray(0)))
        }
        val stat = runBlocking { runCatching { container.fileSystem.stat(vfsPath) }.getOrNull() }
        val modMs = stat?.lastModified ?: payload.mtimeMs
        val mediaItem = MediaItem(
            path = vfsPath,
            name = vfsPath.displayName,
            kind = MediaKind.IMAGE,
            mime = stat?.resolvedMimeType ?: PathUtils.guessMimeType(vfsPath.displayName),
            sizeBytes = stat?.size ?: 0L,
            bestDateMs = modMs,
            modifiedMs = modMs,
        )
        val bmp = runBlocking { runCatching { container.galleryThumbnailCache.loadViewerBitmap(mediaItem, maxPx) }.getOrNull() }
            ?: return errorResponse(404, "Not Found", "Image unavailable")
        val bytes = ByteArrayOutputStream().use { out ->
            bmp.compress(Bitmap.CompressFormat.JPEG, 90, out)
            out.toByteArray()
        }
        headers["Content-Length"] = bytes.size.toString()
        return StreamHttpResponse(200, "OK", "image/jpeg", null, headers, ByteArrayInputStream(bytes))
    }

    private fun handleMedia(
        method: String,
        token: String?,
        rangeHeader: String?,
        queryLookup: (String) -> String?,
    ): StreamHttpResponse {
        val payload = container.streamToken.open(token, StreamTokenKind.MEDIA)
            ?: return errorResponse(403, "Forbidden", "Invalid media token")
        val vfsPath = runCatching { VfsPath.parse(payload.canonicalPath) }.getOrNull()
            ?: return errorResponse(400, "Bad Request", "Malformed path")
        if (!validateVfsPathAllowed(vfsPath)) {
            return errorResponse(403, "Forbidden", "Blocked private path")
        }

        val queryStart = queryLookup("start")
        val queryEnd = queryLookup("end")
        val mime = PathUtils.guessMimeType(vfsPath.displayName)

        return when (vfsPath) {
            is VfsPath.Local -> {
                val file = File(vfsPath.normalized)
                if (!file.isFile || !file.canRead()) {
                    return errorResponse(404, "Not Found", "Not Found")
                }
                serveLocalFile(file, mime, method, rangeHeader, queryStart, queryEnd)
            }
            is VfsPath.Saf -> serveSafMedia(vfsPath, mime, method, rangeHeader, queryStart, queryEnd)
            is VfsPath.ICloud -> serveICloudMedia(vfsPath, mime, method, rangeHeader, queryStart, queryEnd)
            else -> serveGenericVfsMedia(vfsPath, mime, method, rangeHeader, queryStart, queryEnd)
        }
    }

    private fun handlePdf(
        method: String,
        segments: List<String>,
        queryLookup: (String) -> String?,
    ): StreamHttpResponse {
        // /_minifile_stream_/pdf/<sessionId>/page/<index>
        if (segments.size != 4 || segments[2] != "page") {
            return errorResponse(404, "Not Found", "Invalid PDF page route")
        }
        val sessionId = segments[1]
        val pageIndex = segments[3].toIntOrNull()
            ?: return errorResponse(400, "Bad Request", "Invalid page index")
        val widthPx = (queryLookup("width")?.toIntOrNull() ?: 1200).coerceIn(128, 3072)
        val headers = linkedMapOf(
            "Cache-Control" to "private, max-age=30",
            "X-Content-Type-Options" to "nosniff",
        )
        if (method == "HEAD") {
            return StreamHttpResponse(200, "OK", "image/png", null, headers, ByteArrayInputStream(ByteArray(0)))
        }
        val png = container.pdfSessionRegistry.renderPagePng(sessionId, pageIndex, widthPx)
            ?: return errorResponse(404, "Not Found", "PDF session or page not found")
        headers["Content-Length"] = png.size.toString()
        return StreamHttpResponse(200, "OK", "image/png", null, headers, ByteArrayInputStream(png))
    }

    private fun handleText(
        method: String,
        token: String?,
        queryLookup: (String) -> String?,
    ): StreamHttpResponse {
        val payload = container.streamToken.open(token, StreamTokenKind.TEXT)
            ?: return errorResponse(403, "Forbidden", "Invalid text token")
        val vfsPath = runCatching { VfsPath.parse(payload.canonicalPath) }.getOrNull()
            ?: return errorResponse(400, "Bad Request", "Malformed path")
        if (!validateVfsPathAllowed(vfsPath)) {
            return errorResponse(403, "Forbidden", "Blocked private path")
        }
        val charsetName = queryLookup("charset")?.trim()?.takeIf { it.isNotEmpty() }
        val overrideCharset = charsetName?.let { runCatching { Charset.forName(it) }.getOrNull() }
        val maxBytes = (queryLookup("maxBytes")?.toIntOrNull() ?: (20 * 1024 * 1024)).coerceIn(1024, 20 * 1024 * 1024)

        val headers = linkedMapOf(
            "Cache-Control" to "no-store",
            "X-Content-Type-Options" to "nosniff",
            "Content-Security-Policy" to "sandbox",
        )
        if (method == "HEAD") {
            return StreamHttpResponse(200, "OK", "text/plain", "UTF-8", headers, ByteArrayInputStream(ByteArray(0)))
        }
        val decoded = runBlocking {
            runCatching { TextFileCodec.readFile(container.fileSystem, vfsPath, overrideCharset, maxBytes) }.getOrNull()
        } ?: return errorResponse(404, "Not Found", "Unable to read text file")
        val utf8Bytes = decoded.text.toByteArray(StandardCharsets.UTF_8)
        headers["Content-Length"] = utf8Bytes.size.toString()
        return StreamHttpResponse(200, "OK", "text/plain", "UTF-8", headers, ByteArrayInputStream(utf8Bytes))
    }

    private fun handleProbe5g(
        method: String,
        rangeHeader: String?,
        queryLookup: (String) -> String?,
    ): StreamHttpResponse {
        val candidates = listOfNotNull(
            context.getExternalFilesDir(null)?.let { File(it, PROBE_5G_FILENAME) },
            File(File(context.cacheDir, MiniFileFileAccessGuard.EXPORT_SCRATCH_DIR_NAME), PROBE_5G_FILENAME),
        )
        val probeFile = candidates.firstOrNull { f ->
            f.exists() && f.isFile && !MiniFileFileAccessGuard.isSymbolicLink(f)
        } ?: return errorResponse(404, "Not Found", "Probe fixture not present")

        if (MiniFileFileAccessGuard.isBlockedPrivateLocalFile(
                target = probeFile,
                appDataDir = context.dataDir,
                filesDir = context.filesDir,
                cacheDir = context.cacheDir,
                allowExportScratch = true,
                blockPrivateAncestors = true,
            )
        ) {
            return errorResponse(403, "Forbidden", "Forbidden")
        }
        return serveLocalFile(
            file = probeFile,
            mimeType = "application/octet-stream",
            method = method,
            rangeHeader = rangeHeader,
            queryStart = queryLookup("start"),
            queryEnd = queryLookup("end"),
        )
    }

    private fun validateVfsPathAllowed(vfsPath: VfsPath): Boolean {
        if (vfsPath !is VfsPath.Local) return true
        val file = File(vfsPath.normalized)
        return !MiniFileFileAccessGuard.isBlockedPrivateLocalFile(
            target = file,
            appDataDir = runCatching { context.dataDir }.getOrNull(),
            filesDir = runCatching { context.filesDir }.getOrNull(),
            cacheDir = runCatching { context.cacheDir }.getOrNull(),
            allowExportScratch = true,
            blockPrivateAncestors = true,
        )
    }

    private fun serveSafMedia(
        safPath: VfsPath.Saf,
        mimeType: String,
        method: String,
        rangeHeader: String?,
        queryStart: String?,
        queryEnd: String?,
    ): StreamHttpResponse {
        val docUri: Uri = runCatching { container.safFileSystem.buildDocumentUri(safPath) }.getOrNull()
            ?: return errorResponse(404, "Not Found", "SAF document unavailable")
        val statSize = runBlocking { runCatching { container.safFileSystem.stat(safPath)?.size }.getOrNull() } ?: -1L
        val afd = runCatching { context.contentResolver.openAssetFileDescriptor(docUri, "r") }.getOrNull()
            ?: return errorResponse(404, "Not Found", "Cannot open SAF file")
        val fileSize = when {
            afd.length >= 0L -> afd.length
            statSize >= 0L -> statSize
            else -> runCatching { afd.parcelFileDescriptor.statSize }.getOrDefault(-1L)
        }
        if (fileSize < 0L) {
            runCatching { afd.close() }
            return errorResponse(404, "Not Found", "Unknown SAF media size")
        }

        val (mode, range) = resolveModeAndRange(rangeHeader, queryStart, queryEnd, fileSize)
        val headers = baseMediaHeaders()
        if (range.kind == ByteRange.KIND_UNSATISFIABLE) {
            runCatching { afd.close() }
            return unsatisfiableResponse(fileSize, headers)
        }
        val length = range.length()
        val status = if (range.kind == ByteRange.KIND_PARTIAL) 206 else 200
        val reason = if (status == 206) "Partial Content" else "OK"
        if (status == 206) {
            headers["Content-Range"] = "bytes ${range.start}-${range.end}/$fileSize"
        }
        headers["Content-Length"] = length.toString()

        if (method == "HEAD" || length <= 0L) {
            runCatching { afd.close() }
            return StreamHttpResponse(status, reason, mimeType, null, headers, ByteArrayInputStream(ByteArray(0)))
        }

        val stream: InputStream = try {
            val fis = afd.createInputStream()
            when (mode) {
                RequestMode.MODE_A_RANGE_HEADER ->
                    SafSeekableModeAInputStream(
                        afd = afd,
                        fis = fis,
                        totalSize = fileSize,
                        rangeEnd = range.end,
                    )
                RequestMode.MODE_B_QUERY_SLICE ->
                    SafSeekableModeBInputStream(
                        afd = afd,
                        fis = fis,
                        startOffset = range.start,
                        length = length,
                    )
                RequestMode.MODE_C_FULL ->
                    SafSeekableModeBInputStream(
                        afd = afd,
                        fis = fis,
                        startOffset = 0L,
                        length = fileSize,
                    )
            }
        } catch (e: Exception) {
            runCatching { afd.close() }
            return errorResponse(500, "Internal Server Error", e.message ?: "SAF stream open failed")
        }
        return StreamHttpResponse(status, reason, mimeType, null, headers, stream)
    }

    private fun serveICloudMedia(
        icPath: VfsPath.ICloud,
        mimeType: String,
        method: String,
        rangeHeader: String?,
        queryStart: String?,
        queryEnd: String?,
    ): StreamHttpResponse {
        val stat = runBlocking { runCatching { container.icloudFileSystem.stat(icPath) }.getOrNull() }
            ?: return errorResponse(404, "Not Found", "iCloud item not found")
        val cdnUrl = runBlocking { runCatching { container.icloudFileSystem.resolveStreamUrl(icPath) }.getOrNull() }
            ?: return errorResponse(404, "Not Found", "iCloud stream URL unavailable")
        val fileSize = stat.size.coerceAtLeast(0L)

        val (mode, range) = resolveModeAndRange(rangeHeader, queryStart, queryEnd, fileSize)
        val headers = baseMediaHeaders()
        if (range.kind == ByteRange.KIND_UNSATISFIABLE) {
            return unsatisfiableResponse(fileSize, headers)
        }
        val length = range.length()
        val status = if (range.kind == ByteRange.KIND_PARTIAL) 206 else 200
        val reason = if (status == 206) "Partial Content" else "OK"
        if (status == 206) {
            headers["Content-Range"] = "bytes ${range.start}-${range.end}/$fileSize"
        }
        headers["Content-Length"] = length.toString()

        if (method == "HEAD" || length <= 0L) {
            return StreamHttpResponse(status, reason, mimeType, null, headers, ByteArrayInputStream(ByteArray(0)))
        }

        val stream: InputStream = when (mode) {
            RequestMode.MODE_A_RANGE_HEADER ->
                ICloudCookieFreeRangeInputStream(
                    cdnUrl = cdnUrl,
                    totalSize = fileSize,
                    initialOffset = 0L,
                    rangeEnd = range.end,
                    modeA = true,
                )
            RequestMode.MODE_B_QUERY_SLICE ->
                ICloudCookieFreeRangeInputStream(
                    cdnUrl = cdnUrl,
                    totalSize = fileSize,
                    initialOffset = range.start,
                    rangeEnd = range.end,
                    modeA = false,
                )
            RequestMode.MODE_C_FULL ->
                ICloudCookieFreeRangeInputStream(
                    cdnUrl = cdnUrl,
                    totalSize = fileSize,
                    initialOffset = 0L,
                    rangeEnd = fileSize - 1L,
                    modeA = false,
                )
        }
        return StreamHttpResponse(status, reason, mimeType, null, headers, stream)
    }

    private fun serveGenericVfsMedia(
        vfsPath: VfsPath,
        mimeType: String,
        method: String,
        rangeHeader: String?,
        queryStart: String?,
        queryEnd: String?,
    ): StreamHttpResponse {
        val stat = runBlocking { runCatching { container.fileSystem.stat(vfsPath) }.getOrNull() }
            ?: return errorResponse(404, "Not Found", "Not Found")
        val fileSize = stat.size.coerceAtLeast(0L)
        val (mode, range) = resolveModeAndRange(rangeHeader, queryStart, queryEnd, fileSize)
        val headers = baseMediaHeaders()
        if (range.kind == ByteRange.KIND_UNSATISFIABLE) {
            return unsatisfiableResponse(fileSize, headers)
        }
        val length = range.length()
        val status = if (range.kind == ByteRange.KIND_PARTIAL) 206 else 200
        val reason = if (status == 206) "Partial Content" else "OK"
        if (status == 206) {
            headers["Content-Range"] = "bytes ${range.start}-${range.end}/$fileSize"
        }
        headers["Content-Length"] = length.toString()

        if (method == "HEAD" || length <= 0L) {
            return StreamHttpResponse(status, reason, mimeType, null, headers, ByteArrayInputStream(ByteArray(0)))
        }
        val stream = try {
            when (mode) {
                RequestMode.MODE_A_RANGE_HEADER ->
                    LazyVfsModeAInputStream(
                        openAt = { offset -> container.fileSystem.openInput(vfsPath, offset) },
                        totalSize = fileSize,
                        rangeEnd = range.end,
                    )
                RequestMode.MODE_B_QUERY_SLICE ->
                    BoundedInputStream(container.fileSystem.openInput(vfsPath, range.start), length)
                RequestMode.MODE_C_FULL ->
                    BoundedInputStream(container.fileSystem.openInput(vfsPath, 0L), fileSize)
            }
        } catch (e: Exception) {
            return errorResponse(500, "Internal Server Error", e.message ?: "Stream open failed")
        }
        return StreamHttpResponse(status, reason, mimeType, null, headers, stream)
    }

    companion object {
        const val PROBE_5G_FILENAME = "minifile_spike_sparse.bin"

        fun resolveModeAndRange(
            rangeHeader: String?,
            queryStart: String?,
            queryEnd: String?,
            fileSize: Long,
        ): Pair<RequestMode, ByteRange> {
            val trimmedRange = rangeHeader?.trim().orEmpty()
            if (trimmedRange.isNotEmpty()) {
                return RequestMode.MODE_A_RANGE_HEADER to parseRangeHeader(trimmedRange, fileSize)
            }
            val trimmedStart = queryStart?.trim().orEmpty()
            if (trimmedStart.isNotEmpty()) {
                val endPart = queryEnd?.trim().orEmpty()
                return RequestMode.MODE_B_QUERY_SLICE to parseRangeHeader("bytes=$trimmedStart-$endPart", fileSize)
            }
            return RequestMode.MODE_C_FULL to ByteRange.full(fileSize)
        }

        /**
         * Pure-JVM local file Range responder implementing the exact R2-2 Mode A/B/C matrix.
         * Directly unit-tested on >2 GiB sparse files in `MiniFileStreamHandlerTest`.
         */
        fun serveLocalFile(
            file: File,
            mimeType: String,
            method: String,
            rangeHeader: String?,
            queryStart: String?,
            queryEnd: String?,
        ): StreamHttpResponse {
            val fileSize = file.length()
            val (mode, range) = resolveModeAndRange(rangeHeader, queryStart, queryEnd, fileSize)
            val headers = baseMediaHeaders()

            if (range.kind == ByteRange.KIND_UNSATISFIABLE) {
                return unsatisfiableResponse(fileSize, headers)
            }

            val length = range.length()
            val status = if (range.kind == ByteRange.KIND_PARTIAL) 206 else 200
            val reason = if (status == 206) "Partial Content" else "OK"
            if (status == 206) {
                headers["Content-Range"] = "bytes ${range.start}-${range.end}/$fileSize"
            }
            headers["Content-Length"] = length.toString()

            if (method.equals("HEAD", ignoreCase = true) || length <= 0L) {
                return StreamHttpResponse(status, reason, mimeType, null, headers, ByteArrayInputStream(ByteArray(0)))
            }

            return try {
                val stream: InputStream = when (mode) {
                    RequestMode.MODE_A_RANGE_HEADER ->
                        ModeAFileChannelInputStream(
                            file = file,
                            totalSize = fileSize,
                            rangeEnd = range.end,
                        )
                    RequestMode.MODE_B_QUERY_SLICE ->
                        FileChannelSliceInputStream(
                            file = file,
                            startOffset = range.start,
                            length = length,
                        )
                    RequestMode.MODE_C_FULL ->
                        FileChannelSliceInputStream(
                            file = file,
                            startOffset = 0L,
                            length = fileSize,
                        )
                }
                StreamHttpResponse(status, reason, mimeType, null, headers, stream)
            } catch (e: IOException) {
                errorResponse(500, "Internal Server Error", e.message ?: "Failed to open local file")
            }
        }

        /** R2-2 normative rule: `total` when `total <= Int.MAX_VALUE`, `0` strictly above `Int.MAX_VALUE`. */
        fun modeAAvailableHint(totalBytes: Long): Int =
            if (totalBytes in 1L..Int.MAX_VALUE.toLong()) totalBytes.toInt() else 0

        /** Parses RFC 9110 `Range: bytes=...` using 64-bit `Long` offsets (>4 GiB safe). */
        fun parseRangeHeader(header: String?, fileSize: Long): ByteRange {
            if (header == null) return ByteRange.full(fileSize)
            val trimmed = header.trim()
            if (trimmed.isEmpty()) return ByteRange.full(fileSize)
            if (!trimmed.lowercase(Locale.ROOT).startsWith("bytes=")) {
                return ByteRange.full(fileSize)
            }
            val rest = trimmed.substring("bytes=".length)
            if (rest.indexOf(',') >= 0) return ByteRange.full(fileSize)
            val spec = rest.trim()
            val dash = spec.indexOf('-')
            if (dash < 0) return ByteRange.full(fileSize)

            val startText = spec.substring(0, dash).trim()
            val endText = spec.substring(dash + 1).trim()

            if (startText.isEmpty()) {
                if (endText.isEmpty()) return ByteRange.full(fileSize)
                val suffix = endText.toLongOrNull() ?: return ByteRange.full(fileSize)
                if (suffix <= 0L || fileSize <= 0L) return ByteRange.unsatisfiable()
                val start = maxOf(0L, fileSize - suffix)
                return ByteRange.partial(start, fileSize - 1L)
            }

            val start = startText.toLongOrNull() ?: return ByteRange.full(fileSize)
            if (start < 0L) return ByteRange.full(fileSize)

            val end: Long
            if (endText.isNotEmpty()) {
                val requested = endText.toLongOrNull() ?: return ByteRange.full(fileSize)
                if (requested < start) return ByteRange.full(fileSize)
                if (fileSize <= 0L || start >= fileSize) return ByteRange.unsatisfiable()
                end = minOf(requested, fileSize - 1L)
            } else {
                if (fileSize <= 0L || start >= fileSize) return ByteRange.unsatisfiable()
                end = fileSize - 1L
            }
            return ByteRange.partial(start, end)
        }

        private fun baseMediaHeaders(): LinkedHashMap<String, String> = linkedMapOf(
            "Accept-Ranges" to "bytes",
            "Cache-Control" to "no-store",
            "X-Content-Type-Options" to "nosniff",
            "Content-Security-Policy" to "sandbox",
        )

        private fun unsatisfiableResponse(fileSize: Long, headers: MutableMap<String, String>): StreamHttpResponse {
            headers["Content-Range"] = "bytes */$fileSize"
            headers["Content-Length"] = "0"
            return StreamHttpResponse(
                status = 416,
                reason = "Range Not Satisfiable",
                mimeType = "application/octet-stream",
                encoding = null,
                headers = headers,
                body = ByteArrayInputStream(ByteArray(0)),
            )
        }

        internal fun errorResponse(status: Int, reason: String, body: String): StreamHttpResponse =
            StreamHttpResponse(
                status = status,
                reason = reason,
                mimeType = "text/plain",
                encoding = "UTF-8",
                headers = mapOf(
                    "Cache-Control" to "no-store",
                    "X-Content-Type-Options" to "nosniff",
                ),
                body = ByteArrayInputStream(body.toByteArray(StandardCharsets.UTF_8)),
            )

        private fun findHeaderCaseInsensitive(headers: Map<String, String>?, target: String): String? {
            if (headers == null) return null
            for ((k, v) in headers) {
                if (k.equals(target, ignoreCase = true)) return v
            }
            return null
        }
    }

    /**
     * R2-2 Mode A stream over a local `FileChannel`:
     * - Starts at offset `0` (NOT pre-seeked).
     * - `available()` returns `totalSize` when `totalSize <= Int.MAX_VALUE`, and `0` above `Int.MAX_VALUE`.
     * - `skip(n)` performs O(1) `FileChannel.position(pos + skipped)`.
     * - `read(...)` stops strictly at `rangeEnd + 1`.
     */
    class ModeAFileChannelInputStream(
        file: File,
        private val totalSize: Long,
        private val rangeEnd: Long,
    ) : InputStream() {
        private val channel: FileChannel = FileChannel.open(file.toPath(), StandardOpenOption.READ)
        private val limitExclusive: Long = minOf(totalSize, rangeEnd + 1L).coerceAtLeast(0L)
        private var pos: Long = 0L
        private var closed = false

        override fun available(): Int = modeAAvailableHint(totalSize)

        override fun skip(n: Long): Long {
            if (closed) throw IOException("Stream closed")
            if (n <= 0L) return 0L
            val maxSkip = (totalSize - pos).coerceAtLeast(0L)
            val actual = minOf(n, maxSkip)
            if (actual > 0L) {
                pos += actual
                channel.position(pos)
            }
            return actual
        }

        override fun read(): Int {
            val one = ByteArray(1)
            val n = read(one, 0, 1)
            return if (n <= 0) -1 else (one[0].toInt() and 0xFF)
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (closed) throw IOException("Stream closed")
            if (len == 0) return 0
            val remaining = limitExclusive - pos
            if (remaining <= 0L) return -1
            val toRead = minOf(len.toLong(), remaining).toInt()
            val buf = ByteBuffer.wrap(b, off, toRead)
            val n = channel.read(buf)
            if (n <= 0) return -1
            pos += n
            return n
        }

        override fun close() {
            if (!closed) {
                closed = true
                channel.close()
            }
        }
    }

    /** Mode B / Mode C pre-positioned 64-bit `FileChannel` slice stream (WA2Port pattern). */
    class FileChannelSliceInputStream(
        file: File,
        startOffset: Long,
        length: Long,
    ) : InputStream() {
        private val channel: FileChannel = FileChannel.open(file.toPath(), StandardOpenOption.READ)
        private var remaining: Long = length.coerceAtLeast(0L)
        private var closed = false

        init {
            try {
                channel.position(startOffset)
            } catch (e: IOException) {
                runCatching { channel.close() }
                throw e
            }
        }

        override fun available(): Int = minOf(Int.MAX_VALUE.toLong(), remaining.coerceAtLeast(0L)).toInt()

        override fun read(): Int {
            val one = ByteArray(1)
            val n = read(one, 0, 1)
            return if (n <= 0) -1 else (one[0].toInt() and 0xFF)
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (closed) throw IOException("Stream closed")
            if (len == 0) return 0
            if (remaining <= 0L) return -1
            val toRead = minOf(len.toLong(), remaining).toInt()
            val buf = ByteBuffer.wrap(b, off, toRead)
            val n = channel.read(buf)
            if (n <= 0) return -1
            remaining -= n
            return n
        }

        override fun close() {
            if (!closed) {
                closed = true
                channel.close()
            }
        }
    }

    /** Mode A stream over Android SAF `AssetFileDescriptor` using O(1) `FileChannel.position` with pipe fallback. */
    private class SafSeekableModeAInputStream(
        private val afd: android.content.res.AssetFileDescriptor,
        private val fis: FileInputStream,
        private val totalSize: Long,
        rangeEnd: Long,
    ) : InputStream() {
        private val baseOffset: Long = afd.startOffset.coerceAtLeast(0L)
        private val limitExclusive: Long = minOf(totalSize, rangeEnd + 1L).coerceAtLeast(0L)
        private var pos: Long = 0L
        private var closed = false

        override fun available(): Int = modeAAvailableHint(totalSize)

        override fun skip(n: Long): Long {
            if (closed) throw IOException("Stream closed")
            if (n <= 0L) return 0L
            val targetSkip = minOf(n, (totalSize - pos).coerceAtLeast(0L))
            if (targetSkip <= 0L) return 0L
            val sought = runCatching {
                fis.channel.position(baseOffset + pos + targetSkip)
                true
            }.getOrDefault(false)
            if (sought) {
                pos += targetSkip
                return targetSkip
            }
            // Non-seekable SAF pipe fallback: bounded read-discard
            var rem = targetSkip
            val scratch = ByteArray(16 * 1024)
            while (rem > 0L) {
                val r = fis.read(scratch, 0, minOf(rem, scratch.size.toLong()).toInt())
                if (r < 0) break
                rem -= r
                pos += r
            }
            return targetSkip - rem
        }

        override fun read(): Int {
            val one = ByteArray(1)
            val n = read(one, 0, 1)
            return if (n <= 0) -1 else (one[0].toInt() and 0xFF)
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (closed) throw IOException("Stream closed")
            if (len == 0) return 0
            val rem = limitExclusive - pos
            if (rem <= 0L) return -1
            val n = fis.read(b, off, minOf(len.toLong(), rem).toInt())
            if (n <= 0) return -1
            pos += n
            return n
        }

        override fun close() {
            if (!closed) {
                closed = true
                runCatching { fis.close() }
                runCatching { afd.close() }
            }
        }
    }

    /** Mode B / C pre-positioned SAF stream. */
    private class SafSeekableModeBInputStream(
        private val afd: android.content.res.AssetFileDescriptor,
        private val fis: FileInputStream,
        startOffset: Long,
        length: Long,
    ) : InputStream() {
        private var remaining: Long = length.coerceAtLeast(0L)
        private var closed = false

        init {
            if (startOffset > 0L) {
                val baseOffset = afd.startOffset.coerceAtLeast(0L)
                val sought = runCatching {
                    fis.channel.position(baseOffset + startOffset)
                    true
                }.getOrDefault(false)
                if (!sought) {
                    var rem = startOffset
                    val scratch = ByteArray(16 * 1024)
                    while (rem > 0L) {
                        val r = fis.read(scratch, 0, minOf(rem, scratch.size.toLong()).toInt())
                        if (r < 0) break
                        rem -= r
                    }
                }
            }
        }

        override fun available(): Int = minOf(Int.MAX_VALUE.toLong(), remaining.coerceAtLeast(0L)).toInt()

        override fun read(): Int {
            val one = ByteArray(1)
            val n = read(one, 0, 1)
            return if (n <= 0) -1 else (one[0].toInt() and 0xFF)
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (closed) throw IOException("Stream closed")
            if (len == 0) return 0
            if (remaining <= 0L) return -1
            val n = fis.read(b, off, minOf(len.toLong(), remaining).toInt())
            if (n <= 0) return -1
            remaining -= n
            return n
        }

        override fun close() {
            if (!closed) {
                closed = true
                runCatching { fis.close() }
                runCatching { afd.close() }
            }
        }
    }

    /**
     * Lazy upstream cookie-free Range proxy for iCloud CDN media (preserving B7 security invariant:
     * ZERO session cookies sent; ONLY `Range: bytes=<pos>-<rangeEnd>` + `User-Agent: ICLOUD_USER_AGENT`).
     */
    private class ICloudCookieFreeRangeInputStream(
        private val cdnUrl: String,
        private val totalSize: Long,
        initialOffset: Long,
        private val rangeEnd: Long,
        private val modeA: Boolean,
    ) : InputStream() {
        private val limitExclusive: Long = minOf(totalSize, rangeEnd + 1L).coerceAtLeast(0L)
        private var pos: Long = initialOffset.coerceAtLeast(0L)
        private var conn: HttpURLConnection? = null
        private var upstream: InputStream? = null
        private var closed = false

        override fun available(): Int =
            if (modeA) modeAAvailableHint(totalSize) else minOf(Int.MAX_VALUE.toLong(), (limitExclusive - pos).coerceAtLeast(0L)).toInt()

        override fun skip(n: Long): Long {
            if (closed) throw IOException("Stream closed")
            if (n <= 0L) return 0L
            val actual = minOf(n, (totalSize - pos).coerceAtLeast(0L))
            if (upstream == null) {
                // Lazy upstream open hasn't happened yet -> O(1) virtual seek!
                pos += actual
                return actual
            }
            var rem = actual
            val scratch = ByteArray(16 * 1024)
            while (rem > 0L) {
                val r = upstream!!.read(scratch, 0, minOf(rem, scratch.size.toLong()).toInt())
                if (r < 0) break
                rem -= r
                pos += r
            }
            return actual - rem
        }

        private fun ensureOpen(): InputStream {
            upstream?.let { return it }
            @Suppress("DEPRECATION")
            val c = (URL(cdnUrl).openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                instanceFollowRedirects = true
                useCaches = false
                connectTimeout = 15_000
                readTimeout = 30_000
                setRequestProperty("User-Agent", ICLOUD_USER_AGENT)
                // NEVER set Cookie header (B7 security invariant)
                if (pos > 0L || rangeEnd < totalSize - 1L) {
                    setRequestProperty("Range", "bytes=$pos-$rangeEnd")
                }
            }
            val code = c.responseCode
            if (code !in 200..299) {
                c.disconnect()
                throw IOException("iCloud CDN returned HTTP $code")
            }
            val raw = c.inputStream
            // If upstream ignored Range and returned 200 OK while pos > 0, discard leading bytes
            if (code == 200 && pos > 0L) {
                var toSkip = pos
                val scratch = ByteArray(16 * 1024)
                while (toSkip > 0L) {
                    val r = raw.read(scratch, 0, minOf(toSkip, scratch.size.toLong()).toInt())
                    if (r < 0) break
                    toSkip -= r
                }
            }
            conn = c
            upstream = raw
            return raw
        }

        override fun read(): Int {
            val one = ByteArray(1)
            val n = read(one, 0, 1)
            return if (n <= 0) -1 else (one[0].toInt() and 0xFF)
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (closed) throw IOException("Stream closed")
            if (len == 0) return 0
            val rem = limitExclusive - pos
            if (rem <= 0L) return -1
            val s = ensureOpen()
            val n = s.read(b, off, minOf(len.toLong(), rem).toInt())
            if (n <= 0) return -1
            pos += n
            return n
        }

        override fun close() {
            if (!closed) {
                closed = true
                runCatching { upstream?.close() }
                runCatching { conn?.disconnect() }
                upstream = null
                conn = null
            }
        }
    }

    /** Lazy Mode A wrapper for generic remote VFS streams (FTP / Google Drive). */
    private class LazyVfsModeAInputStream(
        private val openAt: (Long) -> InputStream,
        private val totalSize: Long,
        rangeEnd: Long,
    ) : InputStream() {
        private val limitExclusive: Long = minOf(totalSize, rangeEnd + 1L).coerceAtLeast(0L)
        private var pos: Long = 0L
        private var delegate: InputStream? = null
        private var closed = false

        override fun available(): Int = modeAAvailableHint(totalSize)

        override fun skip(n: Long): Long {
            if (closed) throw IOException("Stream closed")
            if (n <= 0L) return 0L
            val actual = minOf(n, (totalSize - pos).coerceAtLeast(0L))
            if (delegate == null) {
                pos += actual
                return actual
            }
            var rem = actual
            val scratch = ByteArray(16 * 1024)
            while (rem > 0L) {
                val r = delegate!!.read(scratch, 0, minOf(rem, scratch.size.toLong()).toInt())
                if (r < 0) break
                rem -= r
                pos += r
            }
            return actual - rem
        }

        override fun read(): Int {
            val one = ByteArray(1)
            val n = read(one, 0, 1)
            return if (n <= 0) -1 else (one[0].toInt() and 0xFF)
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (closed) throw IOException("Stream closed")
            if (len == 0) return 0
            val rem = limitExclusive - pos
            if (rem <= 0L) return -1
            val s = delegate ?: openAt(pos).also { delegate = it }
            val n = s.read(b, off, minOf(len.toLong(), rem).toInt())
            if (n <= 0) return -1
            pos += n
            return n
        }

        override fun close() {
            if (!closed) {
                closed = true
                runCatching { delegate?.close() }
                delegate = null
            }
        }
    }

    private class BoundedInputStream(
        private val delegate: InputStream,
        private var remaining: Long,
    ) : InputStream() {
        private var closed = false

        override fun available(): Int = minOf(Int.MAX_VALUE.toLong(), remaining.coerceAtLeast(0L)).toInt()

        override fun read(): Int {
            if (closed || remaining <= 0L) return -1
            val b = delegate.read()
            if (b >= 0) remaining--
            return b
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (closed) throw IOException("Stream closed")
            if (len == 0) return 0
            if (remaining <= 0L) return -1
            val n = delegate.read(b, off, minOf(len.toLong(), remaining).toInt())
            if (n > 0) remaining -= n
            return n
        }

        override fun close() {
            if (!closed) {
                closed = true
                delegate.close()
            }
        }
    }
}
