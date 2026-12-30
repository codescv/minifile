package com.minifile.explorer.core.icloud

import com.minifile.explorer.core.diag.Diag
import com.minifile.explorer.core.diag.DiagnosticLogRedactor
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.model.Clock
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.MiniJson
import com.minifile.explorer.core.vfs.PathUtils
import kotlinx.coroutines.delay
import java.io.BufferedInputStream
import java.io.ByteArrayInputStream
import java.io.EOFException
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.io.InputStream
import java.time.Instant
import java.util.UUID
import kotlin.math.min

/**
 * Pure-JVM iCloud Drive (`drivews` + `docws`) client (spec §2.5).
 */
class ICloudDriveClient(
    private val session: ICloudSessionClient,
    private val clock: Clock = Clock.SYSTEM,
) {
    companion object {
        private const val DOWNLOAD_BUFFER_BYTES = 64 * 1024
        private val RETRYABLE_WRITE_STATUSES = setOf(429, 502, 503, 504)
    }

    private fun driveBaseUrl(): String =
        session.webserviceUrl("drivews")
            ?: throw ICloudAuthException(
                ICloudAuthErrorKind.REAUTH_REQUIRED,
                AppI18n.current()[Str.ICLOUD_SESSION_EXPIRED],
            )

    private fun docsBaseUrl(): String =
        session.webserviceUrl("docws")
            ?: throw ICloudAuthException(
                ICloudAuthErrorKind.REAUTH_REQUIRED,
                AppI18n.current()[Str.ICLOUD_SESSION_EXPIRED],
            )

    suspend fun listFolder(drivewsid: String = ICloudDriveItem.ROOT_DRIVEWSID): List<ICloudDriveItem> {
        val body = MiniJson.stringify(
            JsonValue.Arr(
                listOf(
                    MiniJson.obj(
                        "drivewsid" to JsonValue.Str(drivewsid),
                        "partialData" to JsonValue.Bool(false),
                        "includeHierarchy" to JsonValue.Bool(false),
                    ),
                ),
            ),
        ).toByteArray(Charsets.UTF_8)

        val resp = session.executeAuthenticated(
            method = "POST",
            url = "${driveBaseUrl()}/retrieveItemDetailsInFolders",
            bodyBytes = body,
            idempotentRead = true,
            pcsService = ICloudPcsService.DRIVE,
        )
        if (resp.status == 404) {
            throw FileNotFoundException("iCloud Drive folder not found: $drivewsid")
        }
        if (resp.status !in 200..299) {
            Diag.breadcrumb(Diag.VFS) {
                "icloud_drive list_http status=${resp.status} body=${DiagnosticLogRedactor.redact(resp.body.take(120))}"
            }
            throw ICloudApiException(
                status = resp.status,
                reason = null,
                message = AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
            )
        }
        val arr = resp.parseJsonValueOrNull() as? JsonValue.Arr
            ?: throw IOException(AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        val firstFolder = arr.items.firstOrNull() as? JsonValue.Obj ?: return emptyList()
        val status = firstFolder.str("status").orEmpty()
        if (status.isNotEmpty() && !status.equals("OK", ignoreCase = true)) {
            if (status.equals("NOT_FOUND", ignoreCase = true)) {
                throw FileNotFoundException("iCloud Drive folder not found: $drivewsid")
            }
            Diag.breadcrumb(Diag.VFS) { "icloud_drive list_status status=$status" }
            throw ICloudApiException(resp.status, status, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
        val rawChildren = firstFolder.arr("items")?.items.orEmpty()
            .mapNotNull { (it as? JsonValue.Obj)?.let(::parseDriveItem) }
        return disambiguateSiblings(rawChildren)
    }

    fun listFolderBlocking(drivewsid: String = ICloudDriveItem.ROOT_DRIVEWSID): List<ICloudDriveItem> {
        val body = MiniJson.stringify(
            JsonValue.Arr(
                listOf(
                    MiniJson.obj(
                        "drivewsid" to JsonValue.Str(drivewsid),
                        "partialData" to JsonValue.Bool(false),
                        "includeHierarchy" to JsonValue.Bool(false),
                    ),
                ),
            ),
        ).toByteArray(Charsets.UTF_8)

        val resp = session.executeAuthenticatedBlocking(
            method = "POST",
            url = "${driveBaseUrl()}/retrieveItemDetailsInFolders",
            bodyBytes = body,
            idempotentRead = true,
            pcsService = ICloudPcsService.DRIVE,
        )
        if (resp.status == 404) {
            throw FileNotFoundException("iCloud Drive folder not found: $drivewsid")
        }
        if (resp.status !in 200..299) {
            Diag.breadcrumb(Diag.VFS) { "icloud_drive list_blocking_http status=${resp.status}" }
            throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
        val arr = resp.parseJsonValueOrNull() as? JsonValue.Arr
            ?: throw IOException("Malformed iCloud Drive folder listing JSON")
        val firstFolder = arr.items.firstOrNull() as? JsonValue.Obj ?: return emptyList()
        val rawChildren = firstFolder.arr("items")?.items.orEmpty()
            .mapNotNull { (it as? JsonValue.Obj)?.let(::parseDriveItem) }
        return disambiguateSiblings(rawChildren)
    }

    fun getDownloadUrlBlocking(drivewsid: String): String {
        val zone = ICloudDriveItem.zoneFromDriveId(drivewsid)
        val docId = ICloudDriveItem.docIdFromDriveId(drivewsid)
        val url = ICloudHttp.appendQuery(
            "${docsBaseUrl()}/ws/${ICloudHttp.urlEncode(zone)}/download/by_id",
            listOf("document_id" to docId),
        )
        val resp = session.executeAuthenticatedBlocking(
            method = "GET",
            url = url,
            idempotentRead = true,
            pcsService = ICloudPcsService.DRIVE,
        )
        if (resp.status == 404) {
            throw FileNotFoundException("iCloud Drive file not found: $drivewsid")
        }
        if (resp.status !in 200..299) {
            Diag.breadcrumb(Diag.VFS) { "icloud_drive download_lookup_http status=${resp.status}" }
            throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
        val obj = resp.parseJsonObjectOrNull()
            ?: throw IOException("Malformed iCloud Drive download lookup JSON")
        val downloadUrl = obj.obj("data_token")?.str("url")?.takeIf { it.isNotBlank() }
            ?: obj.obj("package_token")?.str("url")?.takeIf { it.isNotBlank() }
            ?: throw IOException("iCloud Drive download response missing data_token.url")
        return session.http.hostPolicy.validate(downloadUrl).toASCIIString()
    }

    suspend fun getDownloadUrl(drivewsid: String): String {
        val zone = ICloudDriveItem.zoneFromDriveId(drivewsid)
        val docId = ICloudDriveItem.docIdFromDriveId(drivewsid)
        val url = ICloudHttp.appendQuery(
            "${docsBaseUrl()}/ws/${ICloudHttp.urlEncode(zone)}/download/by_id",
            listOf("document_id" to docId),
        )
        val resp = session.executeAuthenticated(
            method = "GET",
            url = url,
            idempotentRead = true,
            pcsService = ICloudPcsService.DRIVE,
        )
        if (resp.status == 404) {
            throw FileNotFoundException("iCloud Drive file not found: $drivewsid")
        }
        if (resp.status !in 200..299) {
            Diag.breadcrumb(Diag.VFS) { "icloud_drive download_lookup_http status=${resp.status}" }
            throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
        val obj = resp.parseJsonObjectOrNull()
            ?: throw IOException("Malformed iCloud Drive download lookup JSON")
        val downloadUrl = obj.obj("data_token")?.str("url")?.takeIf { it.isNotBlank() }
            ?: obj.obj("package_token")?.str("url")?.takeIf { it.isNotBlank() }
            ?: throw IOException("iCloud Drive download response missing data_token.url")
        return session.http.hostPolicy.validate(downloadUrl).toASCIIString()
    }

    fun openDownloadBlocking(item: ICloudDriveItem, offset: Long = 0L): InputStream {
        require(offset >= 0L) { "Negative offset: $offset" }
        if (item.size == 0L) {
            return ByteArrayInputStream(ByteArray(0))
        }
        val downloadUrl = getDownloadUrlBlocking(item.drivewsid)
        val opened = session.http.openDownloadBlocking(
            url = downloadUrl,
            offset = offset,
            cookieHeader = session.currentCookieHeader(),
            includeCookiesIfEligible = true,
        )
        val buffered = BufferedInputStream(opened.stream, DOWNLOAD_BUFFER_BYTES)
        if (offset > 0L && opened.status == 200) {
            try {
                skipFully(buffered, offset)
            } catch (t: Throwable) {
                runCatching { buffered.close() }
                runCatching { opened.disconnect() }
                throw t
            }
        }
        val expectedBytes = when {
            opened.contentLength < 0L -> -1L
            offset > 0L && opened.status == 200 -> (opened.contentLength - offset).coerceAtLeast(0L)
            else -> opened.contentLength
        }
        return ICloudReconnectInputStream(
            label = item.resolvedDisplayName,
            initialOffset = offset,
            initialExpectedBytes = expectedBytes,
            initialStream = buffered,
            initialDisconnect = opened.disconnect,
            reopenAtOffset = { resumeOffset ->
                val freshUrl = getDownloadUrlBlocking(item.drivewsid)
                session.http.openDownloadBlocking(
                    url = freshUrl,
                    offset = resumeOffset,
                    cookieHeader = session.currentCookieHeader(),
                    includeCookiesIfEligible = true,
                )
            },
        )
    }

    /**
     * 3-step `docws` upload from a single staged temp file with overwrite-after-Step-B safety (spec §2.5).
     */
    fun uploadFileBlocking(
        parentDrivewsid: String,
        filename: String,
        mimeType: String,
        sourceFile: File,
        existingToReplace: ICloudDriveItem? = null,
    ): ICloudDriveItem {
        ICloudNameSanitizer.requireValidWriteName(filename)
        val zone = ICloudDriveItem.zoneFromDriveId(parentDrivewsid)
        val startingDocId = ICloudDriveItem.docIdFromDriveId(parentDrivewsid)
        val fileSize = if (sourceFile.isFile) sourceFile.length() else 0L
        val effectiveMime = mimeType.ifBlank { PathUtils.guessMimeType(filename) }

        // Step A: Request signed upload URL
        val createUploadBody = MiniJson.stringify(
            MiniJson.obj(
                "filename" to JsonValue.Str(filename),
                "type" to JsonValue.Str("FILE"),
                "size" to JsonValue.Str(fileSize.toString()),
                "content_type" to JsonValue.Str(effectiveMime),
            ),
        ).toByteArray(Charsets.UTF_8)

        val stepAResp = session.executeAuthenticatedBlocking(
            method = "POST",
            url = "${docsBaseUrl()}/ws/${ICloudHttp.urlEncode(zone)}/upload/web",
            bodyBytes = createUploadBody,
            pcsService = ICloudPcsService.DRIVE,
        )
        if (stepAResp.status !in 200..299) {
            if (fileSize == 0L && stepAResp.status in setOf(400, 422, 500)) {
                throw ICloudEmptyFileUnsupportedException(AppI18n.current()[Str.ICLOUD_EMPTY_FILE_UNSUPPORTED])
            }
            Diag.breadcrumb(Diag.VFS) { "icloud_drive upload_web_http status=${stepAResp.status}" }
            throw ICloudApiException(
                stepAResp.status,
                null,
                AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
            )
        }
        val stepAArr = stepAResp.parseJsonValueOrNull() as? JsonValue.Arr
        val uploadInfo = stepAArr?.items?.firstOrNull() as? JsonValue.Obj
            ?: throw IOException("Malformed iCloud upload/web response")
        val uploadUrl = uploadInfo.str("url")?.takeIf { it.isNotBlank() }
            ?: throw IOException("iCloud upload/web missing upload URL")
        val documentId = uploadInfo.str("document_id")?.takeIf { it.isNotBlank() }
            ?: throw IOException("iCloud upload/web missing document_id")
        session.http.hostPolicy.validate(uploadUrl)

        // Step B: Stream single temp file via multipart/form-data
        val stepBResp = session.http.uploadMultipartFileBlocking(
            uploadUrl = uploadUrl,
            sourceFile = sourceFile,
            filename = filename,
            contentType = effectiveMime,
            headers = session.commonHeaders(contentType = ""),
            cookieHeader = session.currentCookieHeader(),
        )
        session.absorbResponse(stepBResp)
        if (stepBResp.status !in 200..299) {
            if (fileSize == 0L && stepBResp.status in setOf(400, 422, 500)) {
                throw ICloudEmptyFileUnsupportedException(AppI18n.current()[Str.ICLOUD_EMPTY_FILE_UNSUPPORTED])
            }
            Diag.breadcrumb(Diag.VFS) { "icloud_drive multipart_http status=${stepBResp.status}" }
            throw ICloudApiException(
                stepBResp.status,
                null,
                AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
            )
        }
        val singleFile = stepBResp.parseJsonObjectOrNull()?.obj("singleFile")
        val receipt = singleFile?.str("receipt").orEmpty()
        val fileChecksum = singleFile?.str("fileChecksum").orEmpty()
        val referenceChecksum = singleFile?.str("referenceChecksum").orEmpty()
        val wrappingKey = singleFile?.str("wrappingKey").orEmpty()
        val uploadedSize = singleFile?.long("size", fileSize) ?: fileSize

        // B3: For non-empty files, require a valid Step B singleFile + receipt BEFORE trashing original!
        if (fileSize > 0L && (singleFile == null || receipt.isEmpty())) {
            Diag.breadcrumb(Diag.VFS) {
                "icloud_drive stepB_missing_receipt size=$fileSize hasSingleFile=${singleFile != null}"
            }
            throw ICloudApiException(stepBResp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }

        // Step C (Overwrite safety): ONLY trash existing item AFTER Step B succeeded with valid receipt!
        if (existingToReplace != null) {
            moveItemToTrashBlocking(existingToReplace)
        }

        // Step C: Commit document via update/documents
        val nowMs = clock.nowMs()
        val dataPairs = mutableListOf<Pair<String, JsonValue>>()
        if (receipt.isNotEmpty()) dataPairs.add("receipt" to JsonValue.Str(receipt))
        if (fileChecksum.isNotEmpty()) dataPairs.add("signature" to JsonValue.Str(fileChecksum))
        if (referenceChecksum.isNotEmpty()) dataPairs.add("reference_signature" to JsonValue.Str(referenceChecksum))
        if (wrappingKey.isNotEmpty()) dataPairs.add("wrapping_key" to JsonValue.Str(wrappingKey))
        if (uploadedSize > 0L || fileSize > 0L) dataPairs.add("size" to JsonValue.Num(uploadedSize))

        val commitBody = MiniJson.stringify(
            MiniJson.obj(
                "allow_conflict" to JsonValue.Bool(true),
                "btime" to JsonValue.Num(nowMs),
                "command" to JsonValue.Str("add_file"),
                "create_short_guid" to JsonValue.Bool(true),
                "data" to MiniJson.obj(*dataPairs.toTypedArray()),
                "document_id" to JsonValue.Str(documentId),
                "file_flags" to MiniJson.obj(
                    "is_executable" to JsonValue.Bool(false),
                    "is_hidden" to JsonValue.Bool(false),
                    "is_writable" to JsonValue.Bool(true),
                ),
                "mtime" to JsonValue.Num(nowMs),
                "path" to MiniJson.obj(
                    "path" to JsonValue.Str(filename),
                    "starting_document_id" to JsonValue.Str(startingDocId),
                ),
            ),
        ).toByteArray(Charsets.UTF_8)

        val commitUrl = "${docsBaseUrl()}/ws/${ICloudHttp.urlEncode(zone)}/update/documents"
        var attempt = 0
        while (true) {
            val stepCResp = session.executeAuthenticatedBlocking(
                method = "POST",
                url = commitUrl,
                bodyBytes = commitBody,
                pcsService = ICloudPcsService.DRIVE,
            )
            if (stepCResp.status in 200..299) {
                val root = stepCResp.parseJsonObjectOrNull()
                // B4: Check top-level status.status_code AND per-item results[0].status.status_code
                val topStatusCode = root?.obj("status")?.int("status_code", 0) ?: 0
                if (topStatusCode != 0) {
                    Diag.breadcrumb(Diag.VFS) { "icloud_drive update_documents_top_err code=$topStatusCode" }
                    throw ICloudApiException(stepCResp.status, "status_$topStatusCode", AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
                }
                val firstResult = root?.arr("results")?.items?.firstOrNull() as? JsonValue.Obj
                val itemStatusObj = firstResult?.obj("status")
                val itemStatusCode = itemStatusObj?.int("status_code", 0) ?: 0
                val itemStatusStr = firstResult?.str("status").orEmpty()
                if (itemStatusCode != 0 || (itemStatusStr.isNotEmpty() && !itemStatusStr.equals("OK", ignoreCase = true))) {
                    Diag.breadcrumb(Diag.VFS) {
                        "icloud_drive update_documents_item_err code=$itemStatusCode status=$itemStatusStr"
                    }
                    throw ICloudApiException(
                        stepCResp.status,
                        itemStatusStr.ifEmpty { "status_$itemStatusCode" },
                        AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
                    )
                }
                val doc = firstResult?.obj("document")
                if (doc != null) {
                    return parseCommittedDocument(doc, zone, filename, uploadedSize, nowMs)
                }
                Diag.breadcrumb(Diag.VFS) { "icloud_drive update_documents_missing_document" }
                throw ICloudApiException(stepCResp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
            }
            // Retry safety (N7 / B2): re-list parent before retrying non-idempotent write on 429/502/503/504.
            // Match strictly by documentId (NEVER by filename!), and if re-list fails, do NOT blindly re-POST!
            if (stepCResp.status in RETRYABLE_WRITE_STATUSES && attempt < 2) {
                session.http.sleepBlocking(session.http.computeBackoffMs(attempt))
                val relisted = try {
                    listFolderBlocking(parentDrivewsid)
                } catch (relistErr: Exception) {
                    Diag.breadcrumb(Diag.VFS) {
                        "icloud_drive update_documents_relist_err type=${relistErr.javaClass.simpleName}"
                    }
                    throw ICloudApiException(
                        stepCResp.status,
                        null,
                        AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
                        cause = relistErr,
                    )
                }
                val alreadyLanded = relisted.firstOrNull { it.docwsid == documentId }
                if (alreadyLanded != null) return alreadyLanded
                attempt++
                continue
            }
            if (fileSize == 0L && stepCResp.status in setOf(400, 422, 500)) {
                throw ICloudEmptyFileUnsupportedException(AppI18n.current()[Str.ICLOUD_EMPTY_FILE_UNSUPPORTED])
            }
            Diag.breadcrumb(Diag.VFS) { "icloud_drive update_documents_http status=${stepCResp.status}" }
            throw ICloudApiException(
                stepCResp.status,
                null,
                AppI18n.current()[Str.ICLOUD_REQUEST_FAILED],
            )
        }
    }

    suspend fun createFolder(parentDrivewsid: String, name: String): ICloudDriveItem {
        ICloudNameSanitizer.requireValidWriteName(name)
        val body = MiniJson.stringify(
            MiniJson.obj(
                "destinationDrivewsId" to JsonValue.Str(parentDrivewsid),
                "folders" to JsonValue.Arr(
                    listOf(
                        MiniJson.obj(
                            "clientId" to JsonValue.Str("FOLDER::UNKNOWN_ZONE::TempId-${UUID.randomUUID()}"),
                            "name" to JsonValue.Str(name),
                        ),
                    ),
                ),
            ),
        ).toByteArray(Charsets.UTF_8)

        var attempt = 0
        while (true) {
            val resp = session.executeAuthenticated(
                method = "POST",
                url = "${driveBaseUrl()}/createFolders",
                bodyBytes = body,
                pcsService = ICloudPcsService.DRIVE,
            )
            if (resp.status in 200..299) {
                val obj = resp.parseJsonObjectOrNull()
                val folderObj = obj?.arr("folders")?.items?.firstOrNull() as? JsonValue.Obj
                val parsed = folderObj?.let(::parseDriveItem)
                if (parsed != null && (parsed.status.isEmpty() || parsed.status.equals("OK", ignoreCase = true))) {
                    return parsed
                }
                val innerStatus = parsed?.status.orEmpty()
                if (innerStatus.equals("UNKNOWN", ignoreCase = true) && attempt < 2) {
                    delay(1_000L)
                    val landed = runCatching {
                        listFolder(parentDrivewsid).firstOrNull {
                            it.isFolder && ICloudNameSanitizer.caseFoldKey(it.resolvedDisplayName) == ICloudNameSanitizer.caseFoldKey(name)
                        }
                    }.getOrNull()
                    if (landed != null) return landed
                    attempt++
                    continue
                }
                Diag.breadcrumb(Diag.VFS) { "icloud_drive create_folders_status status=$innerStatus" }
                throw ICloudApiException(resp.status, innerStatus, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
            }
            if (resp.status in RETRYABLE_WRITE_STATUSES && attempt < 2) {
                delay(1_000L)
                val landed = runCatching {
                    listFolder(parentDrivewsid).firstOrNull {
                        it.isFolder && ICloudNameSanitizer.caseFoldKey(it.resolvedDisplayName) == ICloudNameSanitizer.caseFoldKey(name)
                    }
                }.getOrNull()
                if (landed != null) return landed
                attempt++
                continue
            }
            Diag.breadcrumb(Diag.VFS) { "icloud_drive create_folders_http status=${resp.status}" }
            throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
    }

    suspend fun renameItem(item: ICloudDriveItem, newName: String): ICloudDriveItem {
        ICloudNameSanitizer.requireValidWriteName(newName)
        var currentEtag = item.etag
        var retriedConflict = false
        while (true) {
            val body = MiniJson.stringify(
                MiniJson.obj(
                    "items" to JsonValue.Arr(
                        listOf(
                            MiniJson.obj(
                                "drivewsid" to JsonValue.Str(item.drivewsid),
                                "name" to JsonValue.Str(newName),
                                "etag" to JsonValue.Str(currentEtag),
                            ),
                        ),
                    ),
                ),
            ).toByteArray(Charsets.UTF_8)

            val resp = session.executeAuthenticated(
                method = "POST",
                url = "${driveBaseUrl()}/renameItems",
                bodyBytes = body,
                pcsService = ICloudPcsService.DRIVE,
            )
            if (resp.status !in 200..299) {
                Diag.breadcrumb(Diag.VFS) { "icloud_drive rename_http status=${resp.status}" }
                throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
            }
            val first = resp.parseJsonObjectOrNull()?.arr("items")?.items?.firstOrNull() as? JsonValue.Obj
                ?: throw IOException(AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
            val parsed = parseDriveItem(first)
            if (parsed.status.isEmpty() || parsed.status.equals("OK", ignoreCase = true)) {
                return parsed
            }
            if (!retriedConflict && parsed.status.equals("ETAG_CONFLICT", ignoreCase = true)) {
                val refreshedEtag = parsed.etag.ifEmpty {
                    if (item.parentId.isNotEmpty()) {
                        runCatching {
                            listFolder(item.parentId).firstOrNull { it.drivewsid == item.drivewsid }?.etag.orEmpty()
                        }.getOrDefault("")
                    } else {
                        ""
                    }
                }
                if (refreshedEtag.isNotEmpty()) {
                    retriedConflict = true
                    currentEtag = refreshedEtag
                    continue
                }
            }
            Diag.breadcrumb(Diag.VFS) { "icloud_drive rename_status status=${parsed.status}" }
            throw ICloudApiException(resp.status, parsed.status, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
    }

    suspend fun moveItem(item: ICloudDriveItem, dstParentDrivewsid: String): ICloudDriveItem {
        var currentEtag = item.etag
        var retriedConflict = false
        while (true) {
            val body = MiniJson.stringify(
                MiniJson.obj(
                    "destinationDrivewsId" to JsonValue.Str(dstParentDrivewsid),
                    "items" to JsonValue.Arr(
                        listOf(
                            MiniJson.obj(
                                "drivewsid" to JsonValue.Str(item.drivewsid),
                                "etag" to JsonValue.Str(currentEtag),
                                "clientId" to JsonValue.Str(item.drivewsid),
                            ),
                        ),
                    ),
                ),
            ).toByteArray(Charsets.UTF_8)

            val resp = session.executeAuthenticated(
                method = "POST",
                url = "${driveBaseUrl()}/moveItems",
                bodyBytes = body,
                pcsService = ICloudPcsService.DRIVE,
            )
            if (resp.status !in 200..299) {
                Diag.breadcrumb(Diag.VFS) { "icloud_drive move_http status=${resp.status}" }
                throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
            }
            val first = resp.parseJsonObjectOrNull()?.arr("items")?.items?.firstOrNull() as? JsonValue.Obj
                ?: throw IOException(AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
            val parsed = parseDriveItem(first)
            if (parsed.status.isEmpty() || parsed.status.equals("OK", ignoreCase = true)) {
                return parsed
            }
            if (!retriedConflict && parsed.status.equals("ETAG_CONFLICT", ignoreCase = true)) {
                val refreshedEtag = parsed.etag.ifEmpty {
                    if (item.parentId.isNotEmpty()) {
                        runCatching {
                            listFolder(item.parentId).firstOrNull { it.drivewsid == item.drivewsid }?.etag.orEmpty()
                        }.getOrDefault("")
                    } else {
                        ""
                    }
                }
                if (refreshedEtag.isNotEmpty()) {
                    retriedConflict = true
                    currentEtag = refreshedEtag
                    continue
                }
            }
            Diag.breadcrumb(Diag.VFS) { "icloud_drive move_status status=${parsed.status}" }
            throw ICloudApiException(resp.status, parsed.status, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
    }

    suspend fun moveItemToTrash(item: ICloudDriveItem): Boolean {
        var currentEtag = item.etag
        var retriedConflict = false
        while (true) {
            val body = MiniJson.stringify(
                MiniJson.obj(
                    "items" to JsonValue.Arr(
                        listOf(
                            MiniJson.obj(
                                "drivewsid" to JsonValue.Str(item.drivewsid),
                                "etag" to JsonValue.Str(currentEtag),
                                "clientId" to JsonValue.Str(item.drivewsid),
                            ),
                        ),
                    ),
                ),
            ).toByteArray(Charsets.UTF_8)

            val resp = session.executeAuthenticated(
                method = "POST",
                url = "${driveBaseUrl()}/moveItemsToTrash",
                bodyBytes = body,
                pcsService = ICloudPcsService.DRIVE,
            )
            if (resp.status == 404) return true
            if (resp.status !in 200..299) {
                Diag.breadcrumb(Diag.VFS) { "icloud_drive trash_http status=${resp.status}" }
                throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
            }
            val first = resp.parseJsonObjectOrNull()?.arr("items")?.items?.firstOrNull() as? JsonValue.Obj
                ?: return true
            val parsed = parseDriveItem(first)
            if (parsed.status.isEmpty() || parsed.status.equals("OK", ignoreCase = true) ||
                parsed.status.equals("NOT_FOUND", ignoreCase = true)
            ) {
                return true
            }
            if (!retriedConflict && parsed.status.equals("ETAG_CONFLICT", ignoreCase = true)) {
                val refreshedEtag = parsed.etag.ifEmpty {
                    if (item.parentId.isNotEmpty()) {
                        runCatching {
                            listFolder(item.parentId).firstOrNull { it.drivewsid == item.drivewsid }?.etag.orEmpty()
                        }.getOrDefault("")
                    } else {
                        ""
                    }
                }
                if (refreshedEtag.isNotEmpty()) {
                    retriedConflict = true
                    currentEtag = refreshedEtag
                    continue
                }
            }
            Diag.breadcrumb(Diag.VFS) { "icloud_drive trash_status status=${parsed.status}" }
            throw ICloudApiException(resp.status, parsed.status, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
    }

    private fun moveItemToTrashBlocking(item: ICloudDriveItem): Boolean {
        var currentEtag = item.etag
        var retriedConflict = false
        while (true) {
            val body = MiniJson.stringify(
                MiniJson.obj(
                    "items" to JsonValue.Arr(
                        listOf(
                            MiniJson.obj(
                                "drivewsid" to JsonValue.Str(item.drivewsid),
                                "etag" to JsonValue.Str(currentEtag),
                                "clientId" to JsonValue.Str(item.drivewsid),
                            ),
                        ),
                    ),
                ),
            ).toByteArray(Charsets.UTF_8)

            val resp = session.executeAuthenticatedBlocking(
                method = "POST",
                url = "${driveBaseUrl()}/moveItemsToTrash",
                bodyBytes = body,
                pcsService = ICloudPcsService.DRIVE,
            )
            if (resp.status == 404) return true
            if (resp.status !in 200..299) {
                Diag.breadcrumb(Diag.VFS) { "icloud_drive trash_http status=${resp.status}" }
                throw ICloudApiException(resp.status, null, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
            }
            val first = resp.parseJsonObjectOrNull()?.arr("items")?.items?.firstOrNull() as? JsonValue.Obj
                ?: return true
            val parsed = parseDriveItem(first)
            if (parsed.status.isEmpty() || parsed.status.equals("OK", ignoreCase = true) ||
                parsed.status.equals("NOT_FOUND", ignoreCase = true)
            ) {
                return true
            }
            if (!retriedConflict && parsed.status.equals("ETAG_CONFLICT", ignoreCase = true)) {
                val refreshedEtag = parsed.etag.ifEmpty {
                    if (item.parentId.isNotEmpty()) {
                        runCatching {
                            listFolderBlocking(item.parentId).firstOrNull { it.drivewsid == item.drivewsid }?.etag.orEmpty()
                        }.getOrDefault("")
                    } else {
                        ""
                    }
                }
                if (refreshedEtag.isNotEmpty()) {
                    retriedConflict = true
                    currentEtag = refreshedEtag
                    continue
                }
            }
            Diag.breadcrumb(Diag.VFS) { "icloud_drive trash_status status=${parsed.status}" }
            throw ICloudApiException(resp.status, parsed.status, AppI18n.current()[Str.ICLOUD_REQUEST_FAILED])
        }
    }

    suspend fun space(): Pair<Long, Long>? = session.fetchStorageQuota()

    // =========================================================================
    // Parsing & Deterministic Sibling Disambiguation
    // =========================================================================

    private fun parseDriveItem(obj: JsonValue.Obj): ICloudDriveItem {
        val drivewsid = obj.str("drivewsid").orEmpty()
        val zone = obj.str("zone")?.takeIf { it.isNotBlank() } ?: ICloudDriveItem.zoneFromDriveId(drivewsid)
        val docwsid = obj.str("docwsid")?.takeIf { it.isNotBlank() } ?: ICloudDriveItem.docIdFromDriveId(drivewsid)
        val name = obj.str("name").orEmpty()
        val ext = obj.str("extension").orEmpty()
        val type = obj.str("type").orEmpty().ifBlank { "FILE" }
        val fullName = if (ext.isNotEmpty()) "$name.$ext" else name
        return ICloudDriveItem(
            drivewsid = drivewsid,
            docwsid = docwsid,
            itemId = obj.str("item_id").orEmpty(),
            zone = zone,
            name = name,
            extension = ext,
            type = type,
            etag = obj.str("etag").orEmpty(),
            parentId = obj.str("parentId").orEmpty(),
            size = obj.long("size", 0L).coerceAtLeast(0L),
            dateModifiedMs = parseIsoTimestampMs(obj.str("dateModified"))
                ?: parseIsoTimestampMs(obj.str("dateChanged"))
                ?: 0L,
            dateCreatedMs = parseIsoTimestampMs(obj.str("dateCreated")) ?: 0L,
            directChildrenCount = obj.int("directChildrenCount", -1),
            status = obj.str("status").orEmpty(),
            displayName = ICloudNameSanitizer.displaySegment(fullName, drivewsid),
        )
    }

    private fun parseCommittedDocument(
        doc: JsonValue.Obj,
        fallbackZone: String,
        fallbackName: String,
        fallbackSize: Long,
        fallbackNowMs: Long,
    ): ICloudDriveItem {
        val docId = doc.str("document_id").orEmpty()
        val zone = doc.str("zone")?.takeIf { it.isNotBlank() } ?: fallbackZone
        val type = doc.str("type")?.takeIf { it.isNotBlank() } ?: "FILE"
        val rawName = doc.str("name")?.takeIf { it.isNotBlank() } ?: fallbackName
        val ext = doc.str("extension").orEmpty()
        val fullName = if (ext.isNotEmpty() && !rawName.endsWith(".$ext", ignoreCase = true)) "$rawName.$ext" else rawName
        val drivewsid = ICloudDriveItem.constructDriveId(docId, zone, type)
        val mtime = doc.long("mtime", fallbackNowMs)
        val btime = doc.long("btime", mtime)
        return ICloudDriveItem(
            drivewsid = drivewsid,
            docwsid = docId,
            itemId = doc.str("item_id").orEmpty(),
            zone = zone,
            name = rawName,
            extension = if (ext.isNotEmpty() && !rawName.endsWith(".$ext", ignoreCase = true)) ext else "",
            type = type,
            etag = doc.str("etag").orEmpty(),
            parentId = doc.str("parent_id").orEmpty(),
            size = doc.long("size", fallbackSize).coerceAtLeast(0L),
            dateModifiedMs = mtime,
            dateCreatedMs = btime,
            directChildrenCount = 0,
            status = "OK",
            displayName = ICloudNameSanitizer.displaySegment(fullName, drivewsid),
        )
    }

    private fun parseIsoTimestampMs(raw: String?): Long? {
        if (raw.isNullOrBlank()) return null
        return runCatching { Instant.parse(raw).toEpochMilli() }.getOrNull()
    }

    internal fun disambiguateSiblings(items: List<ICloudDriveItem>): List<ICloudDriveItem> {
        if (items.size <= 1) return items
        val sorted = items.sortedBy { it.drivewsid }
        val seenCount = HashMap<String, Int>(sorted.size)
        val usedKeys = HashSet<String>(sorted.size)
        val out = ArrayList<ICloudDriveItem>(sorted.size)
        for (item in sorted) {
            val baseDisp = item.resolvedDisplayName
            val fold = ICloudNameSanitizer.caseFoldKey(baseDisp)
            val prevCount = seenCount[fold] ?: 0
            if (prevCount == 0 && fold !in usedKeys) {
                seenCount[fold] = 1
                usedKeys.add(fold)
                out.add(item.copy(displayName = baseDisp))
            } else {
                val (stem, ext) = PathUtils.splitBaseAndExtension(baseDisp, isDirectory = item.isFolder)
                var num = (prevCount + 1).coerceAtLeast(2)
                var candidate: String
                while (true) {
                    candidate = "$stem ($num)$ext"
                    val cKey = ICloudNameSanitizer.caseFoldKey(candidate)
                    if (cKey !in usedKeys) {
                        usedKeys.add(cKey)
                        break
                    }
                    num++
                }
                seenCount[fold] = num
                out.add(item.copy(displayName = candidate))
            }
        }
        return out
    }

    private fun skipFully(stream: InputStream, bytesToSkip: Long) {
        var remaining = bytesToSkip
        val scratch = ByteArray(8192)
        while (remaining > 0L) {
            val skipped = stream.skip(remaining)
            if (skipped > 0L) {
                remaining -= skipped
                continue
            }
            val toRead = min(remaining, scratch.size.toLong()).toInt()
            val n = stream.read(scratch, 0, toRead)
            if (n < 0) break
            remaining -= n
        }
    }
}

/**
 * Streaming download wrapper with single Range reconnect on mid-body IOException.
 */
internal class ICloudReconnectInputStream(
    private val label: String,
    private val initialOffset: Long,
    initialExpectedBytes: Long,
    initialStream: InputStream,
    initialDisconnect: () -> Unit,
    private val reopenAtOffset: (Long) -> ICloudOpenedStream,
) : InputStream() {

    private var delegate: InputStream = initialStream
    private var disconnectFn: () -> Unit = initialDisconnect
    private var expectedTotalBytes: Long = initialExpectedBytes
    private var bytesDelivered: Long = 0L
    private var reconnectedOnce: Boolean = false
    private var closed: Boolean = false

    override fun read(): Int {
        val one = ByteArray(1)
        val n = read(one, 0, 1)
        return if (n < 0) -1 else (one[0].toInt() and 0xFF)
    }

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        if (closed) throw IOException("Stream closed")
        if (len == 0) return 0
        return try {
            val n = delegate.read(b, off, len)
            if (n > 0) {
                bytesDelivered += n
                n
            } else if (n < 0 && expectedTotalBytes >= 0L && bytesDelivered < expectedTotalBytes) {
                throw EOFException("Premature EOF after $bytesDelivered of $expectedTotalBytes bytes")
            } else {
                n
            }
        } catch (firstErr: IOException) {
            reconnectAndRead(b, off, len, firstErr)
        }
    }

    private fun reconnectAndRead(b: ByteArray, off: Int, len: Int, cause: IOException): Int {
        if (reconnectedOnce) {
            throw IOException("iCloud download failed ($label): ${cause.message}", cause)
        }
        reconnectedOnce = true
        closeCurrentQuietly()

        val resumeOffset = initialOffset + bytesDelivered
        val reopened = try {
            reopenAtOffset(resumeOffset)
        } catch (reopenErr: IOException) {
            throw IOException("iCloud download reconnect failed ($label): ${reopenErr.message}", reopenErr)
        }

        val buffered = BufferedInputStream(reopened.stream, 64 * 1024)
        if (reopened.status == 200 && resumeOffset > 0L) {
            var remaining = resumeOffset
            val scratch = ByteArray(8192)
            while (remaining > 0L) {
                val n = buffered.read(scratch, 0, min(remaining, scratch.size.toLong()).toInt())
                if (n < 0) break
                remaining -= n
            }
        }
        if (reopened.contentLength >= 0L) {
            expectedTotalBytes = when {
                reopened.status == 206 -> bytesDelivered + reopened.contentLength
                else -> (reopened.contentLength - initialOffset).coerceAtLeast(bytesDelivered)
            }
        }
        delegate = buffered
        disconnectFn = reopened.disconnect

        return try {
            val n = delegate.read(b, off, len)
            if (n > 0) {
                bytesDelivered += n
                n
            } else {
                n
            }
        } catch (secondErr: IOException) {
            throw IOException("iCloud download failed ($label): ${secondErr.message}", secondErr)
        }
    }

    private fun closeCurrentQuietly() {
        runCatching { delegate.close() }
        runCatching { disconnectFn() }
    }

    override fun close() {
        if (closed) return
        closed = true
        closeCurrentQuietly()
    }
}
