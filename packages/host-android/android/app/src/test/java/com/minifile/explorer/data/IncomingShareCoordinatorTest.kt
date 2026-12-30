package com.minifile.explorer.data

import com.minifile.explorer.core.model.Clock
import com.minifile.explorer.core.model.GDriveAuthMode
import com.minifile.explorer.core.model.GDriveServerBookmark
import com.minifile.explorer.core.model.InMemoryKeyValueStore
import com.minifile.explorer.core.model.MediaScanNotifier
import com.minifile.explorer.core.share.ShareImportEngine
import com.minifile.explorer.core.share.ShareImportSource
import com.minifile.explorer.core.vfs.FileSystemRepository
import com.minifile.explorer.core.vfs.LocalFileSystem
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.core.vfs.Volume
import com.minifile.explorer.core.vfs.VolumeKind
import com.minifile.explorer.data.share.IncomingShareCoordinator
import com.minifile.explorer.data.share.IncomingSharePayload
import com.minifile.explorer.data.share.ShareDestinationKind
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayInputStream
import java.io.File
import java.io.InputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Migrated regression suite (from legacy `MainViewModelShareDestinationsTest`) covering
 * [IncomingShareCoordinator] quick destinations, friendly labels, and concurrent share queueing.
 */
class IncomingShareCoordinatorTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private lateinit var primaryRoot: File
    private lateinit var testScope: CoroutineScope

    @Before
    fun setUp() {
        primaryRoot = tempFolder.newFolder("storage", "emulated", "0")
        testScope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
    }

    @After
    fun tearDown() {
        testScope.cancel()
    }

    @Test
    fun quickDestinationsIncludeReceivedDownloadsFtpGDriveAndFavorites() = runBlocking {
        val store = InMemoryKeyValueStore()
        val clock = Clock { 1_700_000_000_000L }
        val settingsRepo = SettingsRepository(store, defaultDeviceNameProvider = { "Phone" })
        val favRepo = DefaultFavoritesRepository(store, clock, primaryRoot.absolutePath)
        val ftpRepo = DefaultFtpServersRepository(store, clock)
        val gdriveRepo = DefaultGDriveServersRepository(store, clock)

        val ftp = ftpRepo.add(
            name = "Home NAS",
            host = "192.168.1.50",
            port = 2121,
            anonymous = true,
            username = "anonymous",
            password = "",
            initialPath = "/uploads",
        )
        val gd = gdriveRepo.add(
            GDriveServerBookmark(
                id = "gd-work",
                name = "Work Drive",
                email = "user@example.com",
                authMode = GDriveAuthMode.PASTED_TOKEN,
                initialPath = "/",
            ),
        )

        val fs = FileSystemRepository(listOf(LocalFileSystem()))
        val coordinator = IncomingShareCoordinator(
            scope = testScope,
            settingsRepository = settingsRepo,
            favoritesRepository = favRepo,
            ftpServersRepository = ftpRepo,
            gdriveServersRepository = gdriveRepo,
            icloudServersRepository = null,
            shareImportEngine = ShareImportEngine(fs, MediaScanNotifier.NOOP),
            volumesProvider = {
                listOf(
                    Volume(
                        id = "primary",
                        name = "Internal",
                        kind = VolumeKind.PRIMARY,
                        root = VfsPath.Local(primaryRoot.absolutePath),
                    ),
                )
            },
            primaryStoragePathProvider = { primaryRoot.absolutePath },
            ioDispatcher = Dispatchers.Unconfined,
        )

        val quick = coordinator.buildShareQuickDestinations()
        assertTrue(quick.any { it.kind == ShareDestinationKind.RECEIVED && it.label == "Received" })
        assertTrue(quick.any { it.kind == ShareDestinationKind.DOWNLOADS && it.label == "Downloads" })
        assertTrue(quick.any { it.kind == ShareDestinationKind.GDRIVE && it.path == gd.rootPath && it.label == "Work Drive" })
        assertTrue(quick.any { it.kind == ShareDestinationKind.FTP && it.path == ftp.rootPath && it.label == "Home NAS" })

        assertEquals("Work Drive", coordinator.friendlyShareDestinationLabel(VfsPath.GDrive(gd.id, "/")))
        assertEquals("Work Drive / Scans", coordinator.friendlyShareDestinationLabel(VfsPath.GDrive(gd.id, "/Scans")))
        assertEquals("Home NAS / uploads", coordinator.friendlyShareDestinationLabel(VfsPath.Ftp(ftp.id, "/uploads")))
    }

    @Test
    fun queuesSecondShareWhileSavingAndPresentsAfterFirstCompletes() = runBlocking {
        val store = InMemoryKeyValueStore()
        val clock = Clock { 1_700_000_000_000L }
        val fs = FileSystemRepository(listOf(LocalFileSystem()))
        val coordinator = IncomingShareCoordinator(
            scope = testScope,
            settingsRepository = SettingsRepository(store, defaultDeviceNameProvider = { "Phone" }),
            favoritesRepository = DefaultFavoritesRepository(store, clock, primaryRoot.absolutePath),
            ftpServersRepository = DefaultFtpServersRepository(store, clock),
            gdriveServersRepository = DefaultGDriveServersRepository(store, clock),
            icloudServersRepository = null,
            shareImportEngine = ShareImportEngine(fs, MediaScanNotifier.NOOP),
            volumesProvider = { emptyList() },
            primaryStoragePathProvider = { primaryRoot.absolutePath },
            ioDispatcher = Dispatchers.IO,
        )

        val firstPayload = IncomingSharePayload.Text(
            text = "first",
            subject = "first",
            suggestedFileName = "first.txt",
            byteCount = 5L,
            previewText = "first",
        )
        val secondPayload = IncomingSharePayload.Text(
            text = "second",
            subject = "second",
            suggestedFileName = "second.txt",
            byteCount = 6L,
            previewText = "second",
        )

        coordinator.presentOrQueueIncomingPayload(firstPayload)
        assertEquals("first.txt", coordinator.state.value?.editableFileName)

        val startedLatch = CountDownLatch(1)
        val releaseLatch = CountDownLatch(1)
        val blockingSource = ShareImportSource(
            desiredName = "first.txt",
            sizeBytes = 5L,
            mimeType = "text/plain",
            openInput = {
                object : InputStream() {
                    private val delegate = ByteArrayInputStream("first".toByteArray())
                    override fun read(): Int {
                        startedLatch.countDown()
                        releaseLatch.await(5, TimeUnit.SECONDS)
                        return delegate.read()
                    }
                    override fun read(b: ByteArray, off: Int, len: Int): Int {
                        startedLatch.countDown()
                        releaseLatch.await(5, TimeUnit.SECONDS)
                        return delegate.read(b, off, len)
                    }
                }
            },
        )

        coordinator.startSaveSharedSources(listOf(blockingSource))
        assertTrue("First save should start on IO", startedLatch.await(5, TimeUnit.SECONDS))
        assertTrue(coordinator.state.value?.isSaving == true)

        coordinator.presentOrQueueIncomingPayload(secondPayload)
        assertEquals("first.txt", coordinator.state.value?.editableFileName)
        assertTrue(coordinator.state.value?.isSaving == true)

        releaseLatch.countDown()
        val deadline = System.currentTimeMillis() + 5_000L
        while (System.currentTimeMillis() < deadline) {
            if (coordinator.state.value?.editableFileName == "second.txt") break
            Thread.sleep(20L)
        }
        val current = coordinator.state.value
        assertNotNull(current)
        assertEquals("second.txt", current?.editableFileName)
        assertEquals("first", File(primaryRoot, "Received/first.txt").readText())
    }
}
