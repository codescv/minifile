package com.minifile.explorer.core.icloud

import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.model.Clock
import com.minifile.explorer.core.vfs.AbortableOutputStream
import com.minifile.explorer.core.vfs.FileSystem
import com.minifile.explorer.core.vfs.PathUtils
import com.minifile.explorer.core.vfs.VfsNode
import com.minifile.explorer.core.vfs.VfsPath
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import java.io.BufferedOutputStream
import java.io.ByteArrayInputStream
import java.io.File
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.io.FilterInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * Pure-JVM unified iCloud [FileSystem] implementing [VfsPath.ICloud]:
 * - `/` (read-only virtual root): `iCloud Drive` + `iCloud Photos`
 * - `/iCloud Drive/...` (full read/write VFS via `drivews` + `docws`)
 * - `/iCloud Photos/...` (strictly read-only VFS: Personal Library, Shared Library, Shared Albums)
 *
 * Zero `android.*` / `androidx.*` / `dalvik.*` imports.
 */
class ICloudFileSystem(
    private val serverLookup: (String) -> ICloudServerBookmark?,
    private val secretStore: ICloudSecretStore,
    private val uploadTempDirProvider: () -> File = { File(System.getProperty("java.io.tmpdir"), "icloud_upload_tmp") },
    private val httpFactory: (ICloudServerBookmark) -> ICloudHttp = { ICloudHttp() },
    private val endpointsFactory: (ICloudServerBookmark) -> ICloudEndpoints = { it.effectiveEndpoints() },
    private val chinaEndpointsOverride: ICloudEndpoints? = null,
    private val sharedStreamsStrategiesOverride: List<ICloudSharedStreamsStrategy>? = null,
    private val onSessionUpdated: ((serverId: String, ICloudSessionSecrets, ICloudAccountInfo?) -> Unit)? = null,
    private val clock: Clock = Clock.SYSTEM,
) : FileSystem {

    private data class PendingCreate(
        val parentDrivePath: String,
        val name: String,
        val mimeType: String,
        val createdAtMs: Long,
    )

    private class ServerHandle(
        val serverId: String,
        val session: ICloudSessionClient,
        val drive: ICloudDriveClient,
        val photos: ICloudPhotosClient,
        val sharedStreams: ICloudSharedStreamsClient,
    ) {
        val driveDirCache = ConcurrentHashMap<String, List<ICloudDriveItem>>()
        val pendingCreates = ConcurrentHashMap<String, PendingCreate>()
        val photoAlbumFolderCache = ConcurrentHashMap<String, List<ICloudPhotoAlbum>>()
    }

    private val handles = ConcurrentHashMap<String, ServerHandle>()

    override fun supports(path: VfsPath): Boolean = path is VfsPath.ICloud

    private fun requireICloud(path: VfsPath): VfsPath.ICloud =
        path as? VfsPath.ICloud ?: throw IllegalArgumentException("Expected ICloud path, got $path")

    private fun getOrCreateHandle(serverId: String): ServerHandle {
        val bookmark = serverLookup(serverId)
            ?: throw FileNotFoundException("iCloud server not found: $serverId")
        return handles.computeIfAbsent(serverId) {
            val http = httpFactory(bookmark)
            val session = ICloudSessionClient(
                http = http,
                secretStore = secretStore,
                serverId = serverId,
                initialEndpoints = endpointsFactory(bookmark),
                chinaEndpointsOverride = chinaEndpointsOverride,
                onSessionUpdated = { secrets, info ->
                    onSessionUpdated?.invoke(serverId, secrets, info)
                },
            )
            secretStore.load(serverId)?.let { session.restoreFromSecrets(it, bookmark.region) }
            ServerHandle(
                serverId = serverId,
                session = session,
                drive = ICloudDriveClient(session, clock),
                photos = ICloudPhotosClient(session),
                sharedStreams = ICloudSharedStreamsClient(
                    session = session,
                    clock = clock,
                    strategiesOverride = sharedStreamsStrategiesOverride,
                ),
            )
        }
    }

    fun getSessionClient(serverId: String): ICloudSessionClient? =
        runCatching { getOrCreateHandle(serverId).session }.getOrNull()

    fun invalidateServer(serverId: String) {
        handles.remove(serverId)?.let { h ->
            h.session.markInvalidated()
            h.driveDirCache.clear()
            h.pendingCreates.clear()
            h.photos.invalidateAll()
            h.sharedStreams.invalidateAll()
        }
    }

    fun invalidate(path: VfsPath.ICloud) {
        val handle = handles[path.serverId] ?: return
        val segs = splitSegments(path.normalizedRemotePath)
        when (segs.firstOrNull()) {
            null -> {
                handle.driveDirCache.clear()
                handle.pendingCreates.clear()
                handle.photos.invalidateAll()
                handle.sharedStreams.invalidateAll()
                handle.photoAlbumFolderCache.clear()
            }
            ICLOUD_ROOT_DRIVE -> {
                val relDrive = driveRelPath(segs)
                handle.driveDirCache.remove(relDrive)
                // Drop un-written pending placeholders under this folder on explicit refresh
                val prefix = if (relDrive == "/") "/$ICLOUD_ROOT_DRIVE/" else "/$ICLOUD_ROOT_DRIVE$relDrive/"
                handle.pendingCreates.keys.removeIf { it.startsWith(prefix) || it == path.normalizedRemotePath }
            }
            ICLOUD_ROOT_PHOTOS -> {
                if (segs.getOrNull(1) == ICLOUD_PHOTOS_SHARED_ALBUMS) {
                    handle.sharedStreams.invalidateAll()
                } else {
                    handle.photos.invalidateAll()
                    handle.photoAlbumFolderCache.clear()
                }
            }
        }
    }

    /**
     * R6: Returns a visible localized hint if `/iCloud Photos/Shared Albums` failed soft on its
     * most recent listing (so UI shows a "Couldn't load Shared Albums / Retry" card).
     */
    fun softNoticeFor(path: VfsPath.ICloud): String? {
        val segs = splitSegments(path.normalizedRemotePath)
        if (segs.size < 2 || segs[0] != ICLOUD_ROOT_PHOTOS || segs[1] != ICLOUD_PHOTOS_SHARED_ALBUMS) {
            return null
        }
        val ss = handles[path.serverId]?.sharedStreams ?: return null
        return when (segs.size) {
            2 -> ss.softErrorForRoot()
            3 -> ss.softErrorForAlbumName(segs[2])
            else -> null
        }
    }

    // =========================================================================
    // Path Helpers
    // =========================================================================

    override suspend fun child(dir: VfsPath, name: String): VfsPath {
        val ic = requireICloud(dir)
        val clean = name.trim('/')
        if (clean.isEmpty()) return ic
        val joined = if (ic.normalizedRemotePath == "/") "/$clean" else "${ic.normalizedRemotePath}/$clean"
        return VfsPath.ICloud(ic.serverId, PathUtils.normalizePosixPath(joined))
    }

    override suspend fun parent(path: VfsPath): VfsPath? {
        val ic = requireICloud(path)
        val norm = ic.normalizedRemotePath
        if (norm == "/") return null
        val slash = norm.lastIndexOf('/')
        val parentRemote = if (slash <= 0) "/" else norm.substring(0, slash)
        return VfsPath.ICloud(ic.serverId, parentRemote)
    }

    private fun splitSegments(normalizedRemotePath: String): List<String> =
        normalizedRemotePath.trim('/').split('/').filter { it.isNotEmpty() }

    private fun driveRelPath(segs: List<String>): String {
        if (segs.size <= 1) return "/"
        return "/" + segs.subList(1, segs.size).joinToString("/")
    }

    companion object {
        fun isPhotosPath(path: VfsPath.ICloud): Boolean {
            val norm = path.normalizedRemotePath
            return norm == "/$ICLOUD_ROOT_PHOTOS" || norm.startsWith("/$ICLOUD_ROOT_PHOTOS/")
        }

        fun isDrivePath(path: VfsPath.ICloud): Boolean {
            val norm = path.normalizedRemotePath
            return norm == "/$ICLOUD_ROOT_DRIVE" || norm.startsWith("/$ICLOUD_ROOT_DRIVE/")
        }

        fun isWritablePath(path: VfsPath.ICloud): Boolean = isDrivePath(path)

        /**
         * Returns true when [path] is a leaf iCloud Photos album or rank-range bucket suitable for
         * the one-tap manual "View as gallery" button (`isMediaRootCandidate = true`, `includeSubtree = false`).
         */
        fun isLeafPhotosAlbumPath(path: VfsPath.ICloud): Boolean {
            val segs = path.normalizedRemotePath.trim('/').split('/').filter { it.isNotEmpty() }
            if (segs.size < 3 || segs[0] != ICLOUD_ROOT_PHOTOS) return false
            return segs[1] == ICLOUD_PHOTOS_PERSONAL ||
                segs[1] == ICLOUD_PHOTOS_SHARED_LIBRARY ||
                segs[1] == ICLOUD_PHOTOS_SHARED_ALBUMS
        }
    }

    // =========================================================================
    // Stat, Exists, List & Space
    // =========================================================================

    override suspend fun exists(path: VfsPath): Boolean = stat(path) != null

    override suspend fun stat(path: VfsPath): VfsNode? {
        val ic = requireICloud(path)
        val bookmark = serverLookup(ic.serverId) ?: return null
        val segs = splitSegments(ic.normalizedRemotePath)

        // 1. Virtual root `/`
        if (segs.isEmpty()) {
            return VfsNode(
                path = VfsPath.ICloud(ic.serverId, "/"),
                name = bookmark.name.ifBlank { bookmark.appleId.ifBlank { "iCloud" } },
                isDirectory = true,
                size = 0L,
                lastModified = 0L,
                mimeType = "inode/directory",
                isHidden = false,
                canRead = true,
                canWrite = false,
                childCount = 2,
            )
        }

        // 2. Top-level virtual folders
        if (segs.size == 1) {
            return when (segs[0]) {
                ICLOUD_ROOT_DRIVE -> VfsNode(
                    path = VfsPath.ICloud(ic.serverId, "/$ICLOUD_ROOT_DRIVE"),
                    name = ICLOUD_ROOT_DRIVE,
                    isDirectory = true,
                    size = 0L,
                    lastModified = 0L,
                    mimeType = "inode/directory",
                    isHidden = false,
                    canRead = true,
                    canWrite = true,
                )
                ICLOUD_ROOT_PHOTOS -> VfsNode(
                    path = VfsPath.ICloud(ic.serverId, "/$ICLOUD_ROOT_PHOTOS"),
                    name = ICLOUD_ROOT_PHOTOS,
                    isDirectory = true,
                    size = 0L,
                    lastModified = 0L,
                    mimeType = "inode/directory",
                    isHidden = false,
                    canRead = true,
                    canWrite = false,
                )
                else -> null
            }
        }

        val handle = getOrCreateHandle(ic.serverId)
        return when (segs[0]) {
            ICLOUD_ROOT_DRIVE -> statDrive(handle, ic, segs)
            ICLOUD_ROOT_PHOTOS -> statPhotos(handle, ic, segs)
            else -> null
        }
    }

    override suspend fun list(dir: VfsPath, includeHidden: Boolean): List<VfsNode> {
        val ic = requireICloud(dir)
        val handle = getOrCreateHandle(ic.serverId)
        val segs = splitSegments(ic.normalizedRemotePath)

        // Virtual root `/`
        if (segs.isEmpty()) {
            return listOf(
                VfsNode(
                    path = VfsPath.ICloud(ic.serverId, "/$ICLOUD_ROOT_DRIVE"),
                    name = ICLOUD_ROOT_DRIVE,
                    isDirectory = true,
                    size = 0L,
                    lastModified = 0L,
                    mimeType = "inode/directory",
                    isHidden = false,
                    canRead = true,
                    canWrite = true,
                ),
                VfsNode(
                    path = VfsPath.ICloud(ic.serverId, "/$ICLOUD_ROOT_PHOTOS"),
                    name = ICLOUD_ROOT_PHOTOS,
                    isDirectory = true,
                    size = 0L,
                    lastModified = 0L,
                    mimeType = "inode/directory",
                    isHidden = false,
                    canRead = true,
                    canWrite = false,
                ),
            )
        }

        val allNodes = when (segs[0]) {
            ICLOUD_ROOT_DRIVE -> listDrive(handle, ic, segs)
            ICLOUD_ROOT_PHOTOS -> listPhotos(handle, ic, segs)
            else -> throw FileNotFoundException("Unknown iCloud root section: ${segs[0]}")
        }
        return if (includeHidden) allNodes else allNodes.filterNot { it.isHidden }
    }

    override suspend fun space(path: VfsPath): Pair<Long, Long>? {
        val ic = requireICloud(path)
        val handle = getOrCreateHandle(ic.serverId)
        return handle.drive.space()
    }

    // =========================================================================
    // iCloud Drive Resolution & CRUD
    // =========================================================================

    private suspend fun statDrive(handle: ServerHandle, path: VfsPath.ICloud, segs: List<String>): VfsNode? {
        // Check pending lazy-created placeholder first
        handle.pendingCreates[path.normalizedRemotePath]?.let { pending ->
            return VfsNode(
                path = path,
                name = pending.name,
                isDirectory = false,
                size = 0L,
                lastModified = pending.createdAtMs,
                mimeType = pending.mimeType,
                isHidden = PathUtils.isHiddenName(pending.name),
                canRead = true,
                canWrite = true,
            )
        }
        val item = resolveDriveItem(handle, segs) ?: return null
        return driveItemToVfsNode(path, item)
    }

    private suspend fun listDrive(handle: ServerHandle, dir: VfsPath.ICloud, segs: List<String>): List<VfsNode> {
        val folderId = resolveDriveFolderId(handle, segs)
            ?: throw FileNotFoundException("iCloud Drive folder not found: ${dir.normalizedRemotePath}")
        val relDrive = driveRelPath(segs)
        val items = handle.driveDirCache[relDrive] ?: handle.drive.listFolder(folderId).also {
            handle.driveDirCache[relDrive] = it
        }
        val out = ArrayList<VfsNode>(items.size + 2)
        val existingKeys = HashSet<String>(items.size)
        for (item in items) {
            val disp = item.resolvedDisplayName
            existingKeys.add(ICloudNameSanitizer.caseFoldKey(disp))
            val childPath = VfsPath.ICloud(dir.serverId, "${dir.normalizedRemotePath}/$disp")
            out.add(driveItemToVfsNode(childPath, item))
        }
        // Include any in-memory pending lazy-created placeholders in this folder
        for ((normPath, pending) in handle.pendingCreates) {
            if (pending.parentDrivePath == relDrive) {
                val key = ICloudNameSanitizer.caseFoldKey(pending.name)
                if (key !in existingKeys) {
                    out.add(
                        VfsNode(
                            path = VfsPath.ICloud(dir.serverId, normPath),
                            name = pending.name,
                            isDirectory = false,
                            size = 0L,
                            lastModified = pending.createdAtMs,
                            mimeType = pending.mimeType,
                            isHidden = PathUtils.isHiddenName(pending.name),
                            canRead = true,
                            canWrite = true,
                        ),
                    )
                }
            }
        }
        return out
    }

    private suspend fun resolveDriveFolderId(handle: ServerHandle, segs: List<String>): String? {
        if (segs.size == 1 && segs[0] == ICLOUD_ROOT_DRIVE) {
            return ICloudDriveItem.ROOT_DRIVEWSID
        }
        val item = resolveDriveItem(handle, segs) ?: return null
        return if (item.isFolder) item.drivewsid else null
    }

    private suspend fun resolveDriveItem(handle: ServerHandle, segs: List<String>): ICloudDriveItem? {
        if (segs.size <= 1 || segs[0] != ICLOUD_ROOT_DRIVE) return null
        var currentFolderId = ICloudDriveItem.ROOT_DRIVEWSID
        var currentRel = "/"
        var matched: ICloudDriveItem? = null

        for (i in 1 until segs.size) {
            val targetSeg = segs[i]
            val targetKey = ICloudNameSanitizer.caseFoldKey(targetSeg)
            var children = handle.driveDirCache[currentRel]
            if (children == null) {
                children = try {
                    handle.drive.listFolder(currentFolderId)
                } catch (_: FileNotFoundException) {
                    return null
                }
                handle.driveDirCache[currentRel] = children
            }
            var found = children.firstOrNull { ICloudNameSanitizer.caseFoldKey(it.resolvedDisplayName) == targetKey }
            if (found == null) {
                // One uncached refresh on miss in case item was created externally
                val fresh = try {
                    handle.drive.listFolder(currentFolderId)
                } catch (_: FileNotFoundException) {
                    return null
                }
                handle.driveDirCache[currentRel] = fresh
                found = fresh.firstOrNull { ICloudNameSanitizer.caseFoldKey(it.resolvedDisplayName) == targetKey }
                    ?: return null
            }
            matched = found
            if (i < segs.lastIndex) {
                if (!found.isFolder) return null
                currentFolderId = found.drivewsid
                currentRel = if (currentRel == "/") "/${found.resolvedDisplayName}" else "$currentRel/${found.resolvedDisplayName}"
            }
        }
        return matched
    }

    private fun resolveDriveItemBlocking(handle: ServerHandle, segs: List<String>): ICloudDriveItem? {
        if (segs.size <= 1 || segs[0] != ICLOUD_ROOT_DRIVE) return null
        var currentFolderId = ICloudDriveItem.ROOT_DRIVEWSID
        var currentRel = "/"
        var matched: ICloudDriveItem? = null

        for (i in 1 until segs.size) {
            val targetSeg = segs[i]
            val targetKey = ICloudNameSanitizer.caseFoldKey(targetSeg)
            var children = handle.driveDirCache[currentRel]
            if (children == null) {
                children = try {
                    handle.drive.listFolderBlocking(currentFolderId)
                } catch (_: FileNotFoundException) {
                    return null
                }
                handle.driveDirCache[currentRel] = children
            }
            var found = children.firstOrNull { ICloudNameSanitizer.caseFoldKey(it.resolvedDisplayName) == targetKey }
            if (found == null) {
                val fresh = try {
                    handle.drive.listFolderBlocking(currentFolderId)
                } catch (_: FileNotFoundException) {
                    return null
                }
                handle.driveDirCache[currentRel] = fresh
                found = fresh.firstOrNull { ICloudNameSanitizer.caseFoldKey(it.resolvedDisplayName) == targetKey }
                    ?: return null
            }
            matched = found
            if (i < segs.lastIndex) {
                if (!found.isFolder) return null
                currentFolderId = found.drivewsid
                currentRel = if (currentRel == "/") "/${found.resolvedDisplayName}" else "$currentRel/${found.resolvedDisplayName}"
            }
        }
        return matched
    }

    private fun resolveDriveFolderIdBlocking(handle: ServerHandle, segs: List<String>): String? {
        if (segs.size == 1 && segs[0] == ICLOUD_ROOT_DRIVE) {
            return ICloudDriveItem.ROOT_DRIVEWSID
        }
        val item = resolveDriveItemBlocking(handle, segs) ?: return null
        return if (item.isFolder) item.drivewsid else null
    }

    private fun driveItemToVfsNode(path: VfsPath.ICloud, item: ICloudDriveItem): VfsNode {
        val disp = item.resolvedDisplayName
        return VfsNode(
            path = path,
            name = disp,
            isDirectory = item.isFolder,
            size = if (item.isFolder) 0L else item.size,
            lastModified = item.dateModifiedMs,
            mimeType = if (item.isFolder) "inode/directory" else PathUtils.guessMimeType(disp),
            isHidden = PathUtils.isHiddenName(disp),
            canRead = true,
            canWrite = true,
            childCount = if (item.isFolder) item.directChildrenCount else -1,
        )
    }

    private fun requireDriveWriteTarget(path: VfsPath.ICloud, allowDriveRoot: Boolean) {
        val segs = splitSegments(path.normalizedRemotePath)
        if (segs.isEmpty()) {
            throw IOException(AppI18n.current()[Str.ICLOUD_ROOT_READ_ONLY])
        }
        if (segs[0] == ICLOUD_ROOT_PHOTOS) {
            throw IOException(AppI18n.current()[Str.ICLOUD_PHOTOS_READ_ONLY])
        }
        if (segs[0] != ICLOUD_ROOT_DRIVE) {
            throw IOException(AppI18n.current()[Str.ICLOUD_ROOT_READ_ONLY])
        }
        if (!allowDriveRoot && segs.size == 1) {
            throw IOException("Cannot modify iCloud Drive root folder")
        }
    }

    override suspend fun createDirectory(dir: VfsPath, name: String): VfsPath {
        val icDir = requireICloud(dir)
        requireDriveWriteTarget(icDir, allowDriveRoot = true)
        ICloudNameSanitizer.requireValidWriteName(name)
        val handle = getOrCreateHandle(icDir.serverId)
        val segs = splitSegments(icDir.normalizedRemotePath)
        val parentId = resolveDriveFolderId(handle, segs)
            ?: throw FileNotFoundException("iCloud Drive folder not found: ${icDir.normalizedRemotePath}")
        val parentRel = driveRelPath(segs)

        // Case-insensitive NFC collision check (N8)
        val existingChildren = handle.drive.listFolder(parentId)
        handle.driveDirCache[parentRel] = existingChildren
        val targetKey = ICloudNameSanitizer.caseFoldKey(name)
        val existing = existingChildren.firstOrNull { ICloudNameSanitizer.caseFoldKey(it.resolvedDisplayName) == targetKey }
        if (existing != null) {
            if (existing.isFolder) return child(icDir, existing.resolvedDisplayName)
            throw IOException("A file named '$name' already exists")
        }

        val created = handle.drive.createFolder(parentId, name)
        handle.driveDirCache.remove(parentRel)
        return child(icDir, created.resolvedDisplayName)
    }

    /**
     * Lazy `createFile` (spec §3.2 B4): registers an in-memory pending placeholder without making a
     * wasted 0-byte upload+trash round-trip before `openOutput`.
     */
    override suspend fun createFile(dir: VfsPath, name: String, mime: String): VfsPath {
        val icDir = requireICloud(dir)
        requireDriveWriteTarget(icDir, allowDriveRoot = true)
        ICloudNameSanitizer.requireValidWriteName(name)
        val handle = getOrCreateHandle(icDir.serverId)
        val segs = splitSegments(icDir.normalizedRemotePath)
        val parentId = resolveDriveFolderId(handle, segs)
            ?: throw FileNotFoundException("iCloud Drive folder not found: ${icDir.normalizedRemotePath}")
        val parentRel = driveRelPath(segs)

        val existingChildren = handle.driveDirCache[parentRel] ?: handle.drive.listFolder(parentId).also {
            handle.driveDirCache[parentRel] = it
        }
        val targetKey = ICloudNameSanitizer.caseFoldKey(name)
        val existing = existingChildren.firstOrNull { ICloudNameSanitizer.caseFoldKey(it.resolvedDisplayName) == targetKey }
        if (existing != null) {
            if (existing.isFolder) {
                throw IOException("Cannot overwrite folder '$name' with a file")
            }
            return child(icDir, existing.resolvedDisplayName)
        }

        val targetPath = child(icDir, name) as VfsPath.ICloud
        val safeMime = mime.takeIf { it.isNotBlank() && it != "inode/directory" } ?: PathUtils.guessMimeType(name)
        handle.pendingCreates[targetPath.normalizedRemotePath] = PendingCreate(
            parentDrivePath = parentRel,
            name = name,
            mimeType = safeMime,
            createdAtMs = clock.nowMs(),
        )
        return targetPath
    }

    override suspend fun discardPendingCreate(path: VfsPath) {
        val ic = path as? VfsPath.ICloud ?: return
        handles[ic.serverId]?.pendingCreates?.remove(ic.normalizedRemotePath)
    }

    override suspend fun delete(path: VfsPath): Boolean {
        val ic = requireICloud(path)
        requireDriveWriteTarget(ic, allowDriveRoot = false)
        val handle = getOrCreateHandle(ic.serverId)

        // If it's only a local pending lazy-create placeholder, remove without API call
        if (handle.pendingCreates.remove(ic.normalizedRemotePath) != null) {
            return true
        }

        val segs = splitSegments(ic.normalizedRemotePath)
        val item = resolveDriveItem(handle, segs) ?: return false
        val ok = handle.drive.moveItemToTrash(item)
        if (ok) {
            val parentRel = driveRelPath(segs.dropLast(1))
            handle.driveDirCache.remove(parentRel)
            val deletedRel = driveRelPath(segs)
            handle.driveDirCache.keys.removeIf { it == deletedRel || it.startsWith("$deletedRel/") }
        }
        return ok
    }

    override suspend fun rename(path: VfsPath, newName: String): VfsPath {
        val ic = requireICloud(path)
        requireDriveWriteTarget(ic, allowDriveRoot = false)
        ICloudNameSanitizer.requireValidWriteName(newName)
        val handle = getOrCreateHandle(ic.serverId)
        val segs = splitSegments(ic.normalizedRemotePath)
        val item = resolveDriveItem(handle, segs)
            ?: throw FileNotFoundException("iCloud Drive item not found: ${ic.normalizedRemotePath}")
        val renamed = handle.drive.renameItem(item, newName)
        val parentRel = driveRelPath(segs.dropLast(1))
        handle.driveDirCache.remove(parentRel)
        val oldRel = driveRelPath(segs)
        handle.driveDirCache.keys.removeIf { it == oldRel || it.startsWith("$oldRel/") }
        val parentPath = parent(ic) as VfsPath.ICloud
        return child(parentPath, renamed.resolvedDisplayName)
    }

    override suspend fun moveWithinSameBackend(src: VfsPath, dstDir: VfsPath): VfsPath? {
        val icSrc = src as? VfsPath.ICloud ?: return null
        val icDst = dstDir as? VfsPath.ICloud ?: return null

        // N9: Reject up front if source is read-only (`/`, `/iCloud Drive`, or `/iCloud Photos/...`)
        requireDriveWriteTarget(icSrc, allowDriveRoot = false)
        requireDriveWriteTarget(icDst, allowDriveRoot = true)
        if (icSrc.serverId != icDst.serverId) return null

        if (PathUtils.isAncestor(icSrc, icDst)) {
            throw IOException("Cannot move a folder into itself")
        }
        val handle = getOrCreateHandle(icSrc.serverId)
        val srcSegs = splitSegments(icSrc.normalizedRemotePath)
        val dstSegs = splitSegments(icDst.normalizedRemotePath)
        val srcParentPath = parent(icSrc) as? VfsPath.ICloud ?: throw IOException("Cannot move root")
        if (srcParentPath == icDst) return icSrc

        val srcItem = resolveDriveItem(handle, srcSegs)
            ?: throw FileNotFoundException("iCloud Drive item not found: ${icSrc.normalizedRemotePath}")
        val dstFolderId = resolveDriveFolderId(handle, dstSegs)
            ?: throw FileNotFoundException("iCloud Drive destination folder not found: ${icDst.normalizedRemotePath}")

        return try {
            val moved = handle.drive.moveItem(srcItem, dstFolderId)
            val srcParentRel = driveRelPath(srcSegs.dropLast(1))
            val dstRel = driveRelPath(dstSegs)
            handle.driveDirCache.remove(srcParentRel)
            handle.driveDirCache.remove(dstRel)
            val oldRel = driveRelPath(srcSegs)
            handle.driveDirCache.keys.removeIf { it == oldRel || it.startsWith("$oldRel/") }
            child(icDst, moved.resolvedDisplayName)
        } catch (auth: ICloudAuthException) {
            throw auth
        } catch (apiErr: ICloudApiException) {
            // Different Drive zones (e.g. app container <-> CloudDocs) can reject moveItems -> allow copy+delete fallback
            val srcZone = ICloudDriveItem.zoneFromDriveId(srcItem.drivewsid)
            val dstZone = ICloudDriveItem.zoneFromDriveId(dstFolderId)
            if (srcZone != dstZone) null else throw apiErr
        }
    }

    override suspend fun setLastModified(path: VfsPath, epochMs: Long): Boolean = false

    // =========================================================================
    // iCloud Photos & Shared Albums Read-Only Tree
    // =========================================================================

    private sealed interface PhotosNodeResolution {
        data class VirtualSection(val node: VfsNode) : PhotosNodeResolution
        data class SharedZoneDir(val zone: ICloudPhotoZone, val node: VfsNode) : PhotosNodeResolution
        data class AlbumFolder(val album: ICloudPhotoAlbum, val node: VfsNode) : PhotosNodeResolution
        data class Album(val album: ICloudPhotoAlbum, val node: VfsNode) : PhotosNodeResolution
        data class Bucket(val album: ICloudPhotoAlbum, val bucket: PhotoBucketDescriptor, val node: VfsNode) : PhotosNodeResolution
        data class Photo(val item: ICloudPhotoItem, val bucketCacheKey: String, val node: VfsNode) : PhotosNodeResolution
        data class SharedAlbumDir(val album: ICloudSharedAlbum, val node: VfsNode) : PhotosNodeResolution
        data class SharedAlbumFile(val item: ICloudSharedAlbumItem, val node: VfsNode) : PhotosNodeResolution
    }

    private suspend fun statPhotos(handle: ServerHandle, path: VfsPath.ICloud, segs: List<String>): VfsNode? {
        return resolvePhotosNode(handle, path, segs)?.let { res ->
            when (res) {
                is PhotosNodeResolution.VirtualSection -> res.node
                is PhotosNodeResolution.SharedZoneDir -> res.node
                is PhotosNodeResolution.AlbumFolder -> res.node
                is PhotosNodeResolution.Album -> res.node
                is PhotosNodeResolution.Bucket -> res.node
                is PhotosNodeResolution.Photo -> res.node
                is PhotosNodeResolution.SharedAlbumDir -> res.node
                is PhotosNodeResolution.SharedAlbumFile -> res.node
            }
        }
    }

    private suspend fun listPhotos(handle: ServerHandle, dir: VfsPath.ICloud, segs: List<String>): List<VfsNode> {
        // `/iCloud Photos` -> Personal Library, [Shared Library if present], Shared Albums
        if (segs.size == 1) {
            val zones = handle.photos.discoverZones()
            val out = ArrayList<VfsNode>(3)
            if (zones.primaryZone != null) {
                out.add(readOnlyDirNode(VfsPath.ICloud(dir.serverId, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_PERSONAL"), ICLOUD_PHOTOS_PERSONAL))
            }
            if (zones.sharedLibraryZones.isNotEmpty()) {
                out.add(readOnlyDirNode(VfsPath.ICloud(dir.serverId, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_SHARED_LIBRARY"), ICLOUD_PHOTOS_SHARED_LIBRARY))
            }
            out.add(readOnlyDirNode(VfsPath.ICloud(dir.serverId, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_SHARED_ALBUMS"), ICLOUD_PHOTOS_SHARED_ALBUMS))
            return out
        }

        val resolved = resolvePhotosNode(handle, dir, segs)
            ?: throw FileNotFoundException("iCloud Photos path not found: ${dir.normalizedRemotePath}")

        return when (resolved) {
            is PhotosNodeResolution.VirtualSection -> {
                when (segs[1]) {
                    ICLOUD_PHOTOS_PERSONAL -> {
                        val primary = handle.photos.discoverZones().primaryZone ?: return emptyList()
                        val albums = handle.photos.listLibraryAlbums(primary)
                        cacheAlbumsAt(handle, dir.normalizedRemotePath, albums)
                        albums.map { albumToVfsNode(dir, it) }
                    }
                    ICLOUD_PHOTOS_SHARED_LIBRARY -> {
                        val sharedZones = handle.photos.discoverZones().sharedLibraryZones
                        when {
                            sharedZones.isEmpty() -> emptyList()
                            sharedZones.size == 1 -> {
                                val albums = handle.photos.listLibraryAlbums(sharedZones.first())
                                cacheAlbumsAt(handle, dir.normalizedRemotePath, albums)
                                albums.map { albumToVfsNode(dir, it) }
                            }
                            else -> sharedZones.map { z ->
                                readOnlyDirNode(VfsPath.ICloud(dir.serverId, "${dir.normalizedRemotePath}/${z.zoneName}"), z.zoneName)
                            }
                        }
                    }
                    ICLOUD_PHOTOS_SHARED_ALBUMS -> {
                        val res = handle.sharedStreams.listAlbums()
                        res.albums.map { a ->
                            readOnlyDirNode(VfsPath.ICloud(dir.serverId, "${dir.normalizedRemotePath}/${a.displayName}"), a.displayName)
                        }
                    }
                    else -> emptyList()
                }
            }

            is PhotosNodeResolution.SharedZoneDir -> {
                val albums = handle.photos.listLibraryAlbums(resolved.zone)
                cacheAlbumsAt(handle, dir.normalizedRemotePath, albums)
                albums.map { albumToVfsNode(dir, it) }
            }

            is PhotosNodeResolution.AlbumFolder -> {
                val visited = setOf(resolved.album.recordName)
                val children = handle.photos.listLibraryAlbums(
                    zone = resolved.album.zone,
                    parentFolderRecordName = resolved.album.recordName,
                    visitedFolders = visited,
                )
                cacheAlbumsAt(handle, dir.normalizedRemotePath, children)
                children.map { albumToVfsNode(dir, it) }
            }

            is PhotosNodeResolution.Album -> {
                val listing = handle.photos.listAlbumTopLevel(resolved.album)
                listingPageToNodes(handle, dir, resolved.album, listing)
            }

            is PhotosNodeResolution.Bucket -> {
                val listing = handle.photos.listAlbumBucket(resolved.album, resolved.bucket)
                listingPageToNodes(handle, dir, resolved.album, listing)
            }

            is PhotosNodeResolution.SharedAlbumDir -> {
                val items = handle.sharedStreams.listAlbumItems(resolved.album)
                items.map { item -> sharedItemToVfsNode(dir, item) }
            }

            is PhotosNodeResolution.Photo,
            is PhotosNodeResolution.SharedAlbumFile,
            -> throw IOException("Not a directory: ${dir.normalizedRemotePath}")
        }
    }

    private fun listingPageToNodes(
        handle: ServerHandle,
        dir: VfsPath.ICloud,
        album: ICloudPhotoAlbum,
        listing: AlbumListingPage,
    ): List<VfsNode> {
        val out = ArrayList<VfsNode>(listing.buckets.size + listing.photos.size)
        for (bucket in listing.buckets) {
            val childPath = VfsPath.ICloud(dir.serverId, "${dir.normalizedRemotePath}/${bucket.displayName}")
            out.add(
                readOnlyDirNode(
                    path = childPath,
                    name = bucket.displayName,
                    childCount = if (bucket.isContinuationProbe) -1 else bucket.limit,
                ),
            )
        }
        for (photo in listing.photos) {
            val childPath = VfsPath.ICloud(dir.serverId, "${dir.normalizedRemotePath}/${photo.filename}")
            out.add(photoItemToVfsNode(childPath, photo))
        }
        return out
    }

    private suspend fun resolvePhotosNode(
        handle: ServerHandle,
        path: VfsPath.ICloud,
        segs: List<String>,
    ): PhotosNodeResolution? {
        if (segs.size < 2 || segs[0] != ICLOUD_ROOT_PHOTOS) return null
        val section = segs[1]
        if (segs.size == 2) {
            return when (section) {
                ICLOUD_PHOTOS_PERSONAL,
                ICLOUD_PHOTOS_SHARED_LIBRARY,
                ICLOUD_PHOTOS_SHARED_ALBUMS,
                -> PhotosNodeResolution.VirtualSection(readOnlyDirNode(path, section))
                else -> null
            }
        }

        // Shared Albums branch
        if (section == ICLOUD_PHOTOS_SHARED_ALBUMS) {
            val albumName = segs[2]
            val albums = handle.sharedStreams.listAlbums().albums
            val album = albums.firstOrNull {
                ICloudNameSanitizer.caseFoldKey(it.displayName) == ICloudNameSanitizer.caseFoldKey(albumName)
            } ?: return null
            val albumPath = VfsPath.ICloud(path.serverId, "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_SHARED_ALBUMS/${album.displayName}")
            if (segs.size == 3) {
                return PhotosNodeResolution.SharedAlbumDir(album, readOnlyDirNode(albumPath, album.displayName))
            }
            if (segs.size == 4) {
                val itemName = segs[3]
                val items = handle.sharedStreams.listAlbumItems(album)
                val item = items.firstOrNull {
                    ICloudNameSanitizer.caseFoldKey(it.filename) == ICloudNameSanitizer.caseFoldKey(itemName)
                } ?: return null
                return PhotosNodeResolution.SharedAlbumFile(item, sharedItemToVfsNode(albumPath, item))
            }
            return null
        }

        // Personal Library / Shared Library branch
        val zones = handle.photos.discoverZones()
        val zone: ICloudPhotoZone
        var segIdx: Int
        var curPathStr: String
        when (section) {
            ICLOUD_PHOTOS_PERSONAL -> {
                zone = zones.primaryZone ?: return null
                segIdx = 2
                curPathStr = "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_PERSONAL"
            }
            ICLOUD_PHOTOS_SHARED_LIBRARY -> {
                if (zones.sharedLibraryZones.isEmpty()) return null
                if (zones.sharedLibraryZones.size == 1) {
                    zone = zones.sharedLibraryZones.first()
                    segIdx = 2
                    curPathStr = "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_SHARED_LIBRARY"
                } else {
                    val zoneSeg = segs[2]
                    zone = zones.sharedLibraryZones.firstOrNull { it.zoneName == zoneSeg } ?: return null
                    curPathStr = "/$ICLOUD_ROOT_PHOTOS/$ICLOUD_PHOTOS_SHARED_LIBRARY/${zone.zoneName}"
                    if (segs.size == 3) {
                        return PhotosNodeResolution.SharedZoneDir(zone, readOnlyDirNode(path, zone.zoneName))
                    }
                    segIdx = 3
                }
            }
            else -> return null
        }

        // Walk album folders until we land on an Album
        var parentFolderRec: String? = null
        val visited = HashSet<String>()
        var currentAlbum: ICloudPhotoAlbum? = null

        while (segIdx < segs.size && currentAlbum == null) {
            val targetSeg = segs[segIdx]
            val targetKey = ICloudNameSanitizer.caseFoldKey(targetSeg)
            val levelAlbums = handle.photoAlbumFolderCache[curPathStr]
                ?: handle.photos.listLibraryAlbums(zone, parentFolderRec, visited).also {
                    cacheAlbumsAt(handle, curPathStr, it)
                }
            val matched = levelAlbums.firstOrNull {
                ICloudNameSanitizer.caseFoldKey(it.displayName) == targetKey
            } ?: return null
            val matchedPath = VfsPath.ICloud(path.serverId, "$curPathStr/${matched.displayName}")
            curPathStr = matchedPath.normalizedRemotePath
            segIdx++

            if (matched.isFolder) {
                if (!visited.add(matched.recordName)) return null
                parentFolderRec = matched.recordName
                if (segIdx == segs.size) {
                    return PhotosNodeResolution.AlbumFolder(matched, albumToVfsNode(VfsPath.ICloud(path.serverId, curPathStr.substringBeforeLast('/')), matched))
                }
            } else {
                currentAlbum = matched
                if (segIdx == segs.size) {
                    return PhotosNodeResolution.Album(matched, albumToVfsNode(VfsPath.ICloud(path.serverId, curPathStr.substringBeforeLast('/')), matched))
                }
            }
        }

        val album = currentAlbum ?: return null

        // Walk zero or more bucket subfolders (rank-range or continuation buckets) to a Bucket or Photo file
        var currentListing = handle.photos.listAlbumTopLevel(album)
        var currentBucketKey = handle.photos.bucketCacheKey(album, null)
        while (segIdx < segs.size) {
            val targetSeg = segs[segIdx]
            val targetKey = ICloudNameSanitizer.caseFoldKey(targetSeg)
            val matchedBucket = currentListing.buckets.firstOrNull {
                ICloudNameSanitizer.caseFoldKey(it.displayName) == targetKey
            }
            if (matchedBucket != null) {
                curPathStr = "$curPathStr/${matchedBucket.displayName}"
                segIdx++
                if (segIdx == segs.size) {
                    return PhotosNodeResolution.Bucket(
                        album = album,
                        bucket = matchedBucket,
                        node = readOnlyDirNode(
                            path = VfsPath.ICloud(path.serverId, curPathStr),
                            name = matchedBucket.displayName,
                            childCount = if (matchedBucket.isContinuationProbe) -1 else matchedBucket.limit,
                        ),
                    )
                }
                currentListing = handle.photos.listAlbumBucket(album, matchedBucket)
                currentBucketKey = handle.photos.bucketCacheKey(album, matchedBucket)
                continue
            }

            // Must be a photo leaf at the final segment
            if (segIdx == segs.lastIndex) {
                val photo = currentListing.photos.firstOrNull {
                    ICloudNameSanitizer.caseFoldKey(it.filename) == targetKey
                } ?: return null
                return PhotosNodeResolution.Photo(
                    item = photo,
                    bucketCacheKey = currentBucketKey,
                    node = photoItemToVfsNode(path, photo),
                )
            }
            return null
        }

        return null
    }

    private fun cacheAlbumsAt(handle: ServerHandle, dirPath: String, albums: List<ICloudPhotoAlbum>) {
        handle.photoAlbumFolderCache[dirPath] = albums
    }

    private fun readOnlyDirNode(path: VfsPath.ICloud, name: String, childCount: Int = -1): VfsNode = VfsNode(
        path = path,
        name = name,
        isDirectory = true,
        size = 0L,
        lastModified = 0L,
        mimeType = "inode/directory",
        isHidden = PathUtils.isHiddenName(name),
        canRead = true,
        canWrite = false,
        childCount = childCount,
    )

    private fun albumToVfsNode(parentDir: VfsPath.ICloud, album: ICloudPhotoAlbum): VfsNode {
        val p = VfsPath.ICloud(parentDir.serverId, "${parentDir.normalizedRemotePath}/${album.displayName}")
        return readOnlyDirNode(
            path = p,
            name = album.displayName,
            childCount = album.knownCount?.toInt()?.coerceAtLeast(0) ?: -1,
        )
    }

    private fun photoItemToVfsNode(path: VfsPath.ICloud, photo: ICloudPhotoItem): VfsNode = VfsNode(
        path = path,
        name = photo.filename,
        isDirectory = false,
        size = photo.size,
        lastModified = if (photo.assetDateMs > 0L) photo.assetDateMs else photo.addedDateMs,
        mimeType = photo.mimeType ?: PathUtils.guessMimeType(photo.filename),
        isHidden = PathUtils.isHiddenName(photo.filename),
        canRead = true,
        canWrite = false,
    )

    private fun sharedItemToVfsNode(albumDir: VfsPath.ICloud, item: ICloudSharedAlbumItem): VfsNode {
        val p = VfsPath.ICloud(albumDir.serverId, "${albumDir.normalizedRemotePath}/${item.filename}")
        return VfsNode(
            path = p,
            name = item.filename,
            isDirectory = false,
            size = item.size,
            lastModified = item.dateCreatedMs,
            mimeType = PathUtils.guessMimeType(item.filename),
            isHidden = PathUtils.isHiddenName(item.filename),
            canRead = true,
            canWrite = false,
        )
    }

    // =========================================================================
    // Streaming I/O: openInput & openOutput (AbortableOutputStream)
    // =========================================================================

    override fun openInput(path: VfsPath, offset: Long): InputStream {
        require(offset >= 0L) { "Negative offset: $offset" }
        val ic = requireICloud(path)
        val handle = getOrCreateHandle(ic.serverId)
        val segs = splitSegments(ic.normalizedRemotePath)
        if (segs.size < 2) {
            throw IOException("Cannot open virtual directory for reading: ${ic.normalizedRemotePath}")
        }

        return when (segs[0]) {
            ICLOUD_ROOT_DRIVE -> {
                if (handle.pendingCreates.containsKey(ic.normalizedRemotePath)) {
                    return ByteArrayInputStream(ByteArray(0))
                }
                val item = resolveDriveItemBlocking(handle, segs)
                    ?: throw FileNotFoundException("iCloud Drive file not found: ${ic.normalizedRemotePath}")
                if (item.isFolder) throw IOException("Cannot open folder as file: ${ic.normalizedRemotePath}")
                handle.drive.openDownloadBlocking(item, offset)
            }

            ICLOUD_ROOT_PHOTOS -> {
                val resolved = runBlocking { resolvePhotosNode(handle, ic, segs) }
                    ?: throw FileNotFoundException("iCloud Photo not found: ${ic.normalizedRemotePath}")
                when (resolved) {
                    is PhotosNodeResolution.Photo -> {
                        // B5: Pin bucket cache entry for the full lifetime of the stream!
                        handle.photos.pin(resolved.bucketCacheKey)
                        try {
                            val raw = handle.photos.openDownloadBlocking(resolved.item, offset)
                            object : FilterInputStream(raw) {
                                @Volatile private var closed = false
                                override fun close() {
                                    if (closed) return
                                    closed = true
                                    try {
                                        super.close()
                                    } finally {
                                        handle.photos.unpin(resolved.bucketCacheKey)
                                    }
                                }
                            }
                        } catch (t: Throwable) {
                            handle.photos.unpin(resolved.bucketCacheKey)
                            throw t
                        }
                    }

                    is PhotosNodeResolution.SharedAlbumFile -> {
                        handle.sharedStreams.openDownloadBlocking(resolved.item, offset)
                    }

                    else -> throw IOException("Cannot open directory as file: ${ic.normalizedRemotePath}")
                }
            }

            else -> throw FileNotFoundException("Unknown iCloud path: ${ic.normalizedRemotePath}")
        }
    }

    override fun openOutput(path: VfsPath, append: Boolean): OutputStream {
        val ic = requireICloud(path)
        if (append) {
            throw IOException("Append is not supported on iCloud Drive")
        }
        requireDriveWriteTarget(ic, allowDriveRoot = false)
        val leafName = ic.displayName
        ICloudNameSanitizer.requireValidWriteName(leafName)

        val handle = getOrCreateHandle(ic.serverId)
        val segs = splitSegments(ic.normalizedRemotePath)
        val parentSegs = segs.dropLast(1)
        val parentId = resolveDriveFolderIdBlocking(handle, parentSegs)
            ?: throw FileNotFoundException("iCloud Drive parent folder not found")
        val parentRel = driveRelPath(parentSegs)

        val siblings = handle.driveDirCache[parentRel] ?: handle.drive.listFolderBlocking(parentId).also {
            handle.driveDirCache[parentRel] = it
        }
        val targetKey = ICloudNameSanitizer.caseFoldKey(leafName)
        val existing = siblings.firstOrNull { ICloudNameSanitizer.caseFoldKey(it.resolvedDisplayName) == targetKey }
        if (existing != null && existing.isFolder) {
            throw IOException("Cannot overwrite directory '$leafName' with a file")
        }

        val mime = handle.pendingCreates[ic.normalizedRemotePath]?.mimeType
            ?: PathUtils.guessMimeType(leafName)
        val tempDir = uploadTempDirProvider().apply { mkdirs() }
        val tempFile = File(tempDir, "icloud_up_${UUID.randomUUID().toString().replace("-", "")}.tmp")

        return ICloudUploadOutputStream(
            targetNormalizedPath = ic.normalizedRemotePath,
            parentRelPath = parentRel,
            parentDrivewsid = parentId,
            filename = leafName,
            mimeType = mime,
            existingToReplace = existing,
            tempFile = tempFile,
            handle = handle,
        )
    }

    // =========================================================================
    // Thumbnails, Viewer Previews & Signed CDN Streaming URLs (ZERO Cookies!)
    // =========================================================================

    suspend fun fetchThumbnailBytes(path: VfsPath.ICloud, maxPx: Int = 256): ByteArray? {
        val handle = try {
            getOrCreateHandle(path.serverId)
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Exception) {
            return null
        }
        val segs = splitSegments(path.normalizedRemotePath)
        if (segs.size < 2 || segs[0] != ICLOUD_ROOT_PHOTOS) return null
        val resolved = try {
            resolvePhotosNode(handle, path, segs)
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Exception) {
            return null
        } ?: return null
        return when (resolved) {
            is PhotosNodeResolution.Photo -> handle.photos.fetchThumbnailBytes(resolved.item)
            is PhotosNodeResolution.SharedAlbumFile -> handle.sharedStreams.fetchThumbnailBytes(resolved.item)
            else -> null
        }
    }

    suspend fun fetchPreviewBytes(path: VfsPath.ICloud, maxPx: Int = 2048): ByteArray? {
        val handle = try {
            getOrCreateHandle(path.serverId)
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Exception) {
            return null
        }
        val segs = splitSegments(path.normalizedRemotePath)
        if (segs.size < 2) return null
        return when (segs[0]) {
            ICLOUD_ROOT_PHOTOS -> {
                val resolved = try {
                    resolvePhotosNode(handle, path, segs)
                } catch (ce: CancellationException) {
                    throw ce
                } catch (_: Exception) {
                    return null
                } ?: return null
                when (resolved) {
                    is PhotosNodeResolution.Photo -> handle.photos.fetchPreviewBytes(resolved.item)
                    is PhotosNodeResolution.SharedAlbumFile -> handle.sharedStreams.fetchPreviewBytes(resolved.item)
                    else -> null
                }
            }
            ICLOUD_ROOT_DRIVE -> {
                val item = resolveDriveItem(handle, segs) ?: return null
                if (item.isFolder || item.size <= 0L || item.size > 32L * 1024L * 1024L) return null
                val url = try {
                    handle.drive.getDownloadUrl(item.drivewsid)
                } catch (ce: CancellationException) {
                    throw ce
                } catch (_: Exception) {
                    return null
                }
                try {
                    handle.session.http.fetchBytesCancellable(url, maxBytes = 32 * 1024 * 1024)
                } catch (ce: CancellationException) {
                    throw ce
                } catch (_: Exception) {
                    null
                }
            }
            else -> null
        }
    }

    /**
     * Resolves a fresh signed CDN streaming URL suitable for Android `MediaPlayer`
     * (paired ONLY with `User-Agent`, NEVER with session cookies!).
     */
    suspend fun resolveStreamUrl(path: VfsPath.ICloud): String? {
        val handle = runCatching { getOrCreateHandle(path.serverId) }.getOrNull() ?: return null
        val segs = splitSegments(path.normalizedRemotePath)
        if (segs.size < 2) return null
        val url = when (segs[0]) {
            ICLOUD_ROOT_DRIVE -> {
                val item = resolveDriveItem(handle, segs) ?: return null
                if (item.isFolder) return null
                handle.drive.getDownloadUrl(item.drivewsid)
            }
            ICLOUD_ROOT_PHOTOS -> {
                val resolved = resolvePhotosNode(handle, path, segs) ?: return null
                when (resolved) {
                    is PhotosNodeResolution.Photo -> handle.photos.lookupDownloadUrl(resolved.item)
                    is PhotosNodeResolution.SharedAlbumFile -> handle.sharedStreams.resolveStreamUrl(resolved.item)
                    else -> return null
                }
            }
            else -> return null
        }
        return handle.session.http.hostPolicy.validate(url).toASCIIString()
    }

    // =========================================================================
    // ICloudUploadOutputStream: Single Temp File + AbortableOutputStream (B4, R1)
    // =========================================================================

    private class ICloudUploadOutputStream(
        private val targetNormalizedPath: String,
        private val parentRelPath: String,
        private val parentDrivewsid: String,
        private val filename: String,
        private val mimeType: String,
        private val existingToReplace: ICloudDriveItem?,
        private val tempFile: File,
        private val handle: ServerHandle,
    ) : OutputStream(), AbortableOutputStream {

        private val fileOut = BufferedOutputStream(FileOutputStream(tempFile), 64 * 1024)
        @Volatile private var aborted = false
        @Volatile private var closed = false

        override fun abortWithoutCommit() {
            aborted = true
            runCatching { fileOut.close() }
            runCatching { tempFile.delete() }
            if (existingToReplace == null) {
                handle.pendingCreates.remove(targetNormalizedPath)
            }
        }

        override fun write(b: Int) {
            if (closed || aborted) throw IOException("iCloud upload stream already closed or aborted")
            fileOut.write(b)
        }

        override fun write(b: ByteArray, off: Int, len: Int) {
            if (closed || aborted) throw IOException("iCloud upload stream already closed or aborted")
            fileOut.write(b, off, len)
        }

        override fun flush() {
            if (closed || aborted) return
            fileOut.flush()
        }

        override fun close() {
            if (closed) return
            closed = true
            if (aborted) {
                runCatching { fileOut.close() }
                runCatching { tempFile.delete() }
                return
            }
            try {
                fileOut.flush()
                fileOut.close()
                val committed = handle.drive.uploadFileBlocking(
                    parentDrivewsid = parentDrivewsid,
                    filename = filename,
                    mimeType = mimeType,
                    sourceFile = tempFile,
                    existingToReplace = existingToReplace,
                )
                updateParentCacheWithCommitted(committed)
            } finally {
                // Always clear any pending placeholder on BOTH commit and failure (N1: no ghost 0-byte file!)
                handle.pendingCreates.remove(targetNormalizedPath)
                runCatching { fileOut.close() }
                runCatching { tempFile.delete() }
            }
        }

        private fun updateParentCacheWithCommitted(committed: ICloudDriveItem) {
            val prev = handle.driveDirCache[parentRelPath]
            if (prev == null) return
            val targetKey = ICloudNameSanitizer.caseFoldKey(committed.resolvedDisplayName)
            val filtered = prev.filterNot {
                it.drivewsid == existingToReplace?.drivewsid ||
                    ICloudNameSanitizer.caseFoldKey(it.resolvedDisplayName) == targetKey
            }
            handle.driveDirCache[parentRelPath] = handle.drive.disambiguateSiblings(filtered + committed)
        }
    }
}
