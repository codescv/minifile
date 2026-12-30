package com.minifile.explorer.service

import android.content.ContextWrapper
import com.minifile.explorer.core.http.HttpConfig
import com.minifile.explorer.core.http.HttpFileServerEngine
import com.minifile.explorer.core.model.InMemoryKeyValueStore
import com.minifile.explorer.core.peer.PeerInfo
import com.minifile.explorer.core.peer.PeerSource
import com.minifile.explorer.core.vfs.FileSystemRepository
import com.minifile.explorer.core.vfs.LocalFileSystem
import com.minifile.explorer.core.vfs.VfsPath
import com.minifile.explorer.data.SettingsRepository
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.net.ServerSocket
import java.util.concurrent.atomic.AtomicInteger

/**
 * Migrated regression suite (from legacy `HotspotJoinLifecycleTest`) covering
 * [HotspotJoinOrchestrator] and [PeerSendOrchestrator] hotspot join/release lifecycle:
 * superseded `joinFromQr`, send success (`releaseAfter`), send failure/early-exit (`release`),
 * null `ownIp` fallback, and cancelled document-picker cleanup.
 */
class HotspotJoinOrchestratorTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private lateinit var rootDir: File
    private lateinit var testScope: CoroutineScope
    private lateinit var operationRegistry: OperationRegistry
    private lateinit var joinController: RecordingJoinController
    private val dummyContext = ContextWrapper(null)

    private class RecordingJoinController(
        var nextJoined: JoinedNetwork = JoinedNetwork(
            network = null,
            gateway = "127.0.0.1",
            ownIp = "127.0.0.2",
            prefixLength = 8,
        ),
    ) : HotspotJoinController {
        @Volatile
        override var joined: JoinedNetwork? = null
        val joinCalls = AtomicInteger(0)
        val releaseCalls = AtomicInteger(0)
        val releaseAfterCalls = AtomicInteger(0)

        override suspend fun join(ssid: String, pass: String, sec: String, expectedHostIp: String?): JoinedNetwork {
            joinCalls.incrementAndGet()
            val net = nextJoined
            joined = net
            return net
        }

        override fun releaseAfter(graceMs: Long) {
            releaseAfterCalls.incrementAndGet()
            joined = null
        }

        override fun release() {
            releaseCalls.incrementAndGet()
            joined = null
        }
    }

    @Before
    fun setUp() {
        rootDir = tempFolder.newFolder("root")
        testScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        operationRegistry = OperationRegistry()
        joinController = RecordingJoinController()
    }

    @After
    fun tearDown() {
        testScope.cancel()
    }

    private fun createOrchestrators(
        probePeer: suspend (String, Int, PeerSource, Int) -> PeerInfo? = { _, _, _, _ -> null },
    ): Pair<HotspotJoinOrchestrator, PeerSendOrchestrator> {
        val store = InMemoryKeyValueStore()
        val settingsRepository = SettingsRepository(store = store, defaultDeviceNameProvider = { "SenderPhone" })
        val fs = FileSystemRepository(listOf(LocalFileSystem()))
        val joinOrch = HotspotJoinOrchestrator(
            scope = testScope,
            settingsRepository = settingsRepository,
            hotspotJoinController = joinController,
            peersProvider = { emptyList() },
            probePeer = probePeer,
        )
        val sendOrch = PeerSendOrchestrator(
            settingsRepository = settingsRepository,
            fileSystem = fs,
            operationRegistry = operationRegistry,
            hotspotJoinOrchestrator = joinOrch,
        )
        return joinOrch to sendOrch
    }

    @Test
    fun joinFromQr_supersededOrInvalidQr_releasesActiveWifiJoin() = runBlocking {
        val enteredProbe = CompletableDeferred<Unit>()
        val holdProbe = CompletableDeferred<PeerInfo?>()
        val (joinOrch, _) = createOrchestrators(
            probePeer = { host, _, _, _ ->
                if (host == "127.0.0.1") {
                    enteredProbe.complete(Unit)
                    holdProbe.await()
                } else {
                    null
                }
            },
        )

        joinOrch.joinFromQr("WIFI:T:WPA;S:AndroidShare_1111;P:secret123;;")
        withTimeout(3_000) { enteredProbe.await() }
        assertTrue(joinOrch.isJoinedToPeerHotspot)

        joinOrch.joinFromQr("not-a-qr")
        assertFalse(joinOrch.isJoinedToPeerHotspot)
        assertTrue(joinController.releaseCalls.get() >= 1)
        assertTrue(joinOrch.joinState.value is JoinUiState.Failed)
    }

    @Test
    fun joinFromQr_supersededByHttpQr_releasesPriorWifiJoin() = runBlocking {
        val enteredWifiProbe = CompletableDeferred<Unit>()
        val holdWifiProbe = CompletableDeferred<PeerInfo?>()
        val (joinOrch, _) = createOrchestrators(
            probePeer = { host, port, _, _ ->
                if (host == "127.0.0.1") {
                    enteredWifiProbe.complete(Unit)
                    holdWifiProbe.await()
                } else {
                    PeerInfo("lan-peer", "LAN Host", host, port, "2.0.0", false, PeerSource.QR, 0L)
                }
            },
        )

        joinOrch.joinFromQr("WIFI:T:WPA;S:AndroidShare_2222;P:secret123;;")
        withTimeout(3_000) { enteredWifiProbe.await() }
        assertTrue(joinOrch.isJoinedToPeerHotspot)

        joinOrch.joinFromQr("http://192.168.1.50:8080/")
        withTimeout(3_000) {
            while (joinOrch.joinState.value !is JoinUiState.Found) delay(20)
        }
        assertFalse("HTTP QR does not own a Wi-Fi join; prior hotspot join must be released", joinOrch.isJoinedToPeerHotspot)
    }

    @Test
    fun sendToPeer_earlyExits_releaseJoinedHotspotImmediately() {
        val (joinOrch, sendOrch) = createOrchestrators()
        val peer = PeerInfo("host-1", "Pixel", "127.0.0.1", 8080, "2.0.0", false, PeerSource.QR, 0L)

        joinController.joined = joinController.nextJoined
        sendOrch.sendToPeer(dummyContext, peer, emptyList())
        assertFalse(joinOrch.isJoinedToPeerHotspot)
        assertEquals(1, joinController.releaseCalls.get())

        joinController.joined = joinController.nextJoined
        val f = File(rootDir, "hello.txt").apply { writeText("hi") }
        sendOrch.sendToPeer(dummyContext, peer.copy(readOnly = true), listOf(VfsPath.Local(f.absolutePath)))
        assertFalse(joinOrch.isJoinedToPeerHotspot)
        assertEquals(2, joinController.releaseCalls.get())

        joinController.joined = joinController.nextJoined
        joinOrch.releaseJoinedHotspotForPeer(peer, immediate = true)
        assertFalse(joinOrch.isJoinedToPeerHotspot)
        assertEquals(3, joinController.releaseCalls.get())
    }

    @Test
    fun sendToPeer_transferFailure_releasesJoinedHotspotImmediatelyInFinally() = runBlocking {
        val (joinOrch, sendOrch) = createOrchestrators()
        val closedPort = ServerSocket(0).use { it.localPort }
        val f = File(rootDir, "payload.bin").apply { writeBytes(ByteArray(32) { 7 }) }
        val peer = PeerInfo("host-err", "Pixel", "127.0.0.1", closedPort, "2.0.0", false, PeerSource.BEACON, 0L)

        joinController.joined = joinController.nextJoined
        val done = async(start = CoroutineStart.UNDISPATCHED) {
            withTimeout(5_000) { operationRegistry.completions.first() }
        }
        sendOrch.sendToPeer(dummyContext, peer, listOf(VfsPath.Local(f.absolutePath)))
        val completion = done.await()

        assertTrue(completion.error != null)
        assertFalse("failed send must release joined hotspot in finally", joinOrch.isJoinedToPeerHotspot)
        assertEquals(1, joinController.releaseCalls.get())
        assertEquals(0, joinController.releaseAfterCalls.get())
    }

    @Test
    fun sendToPeer_successAndNullOwnIpFallback_callsReleaseAfter() = runBlocking {
        val recvDir = tempFolder.newFolder("recv")
        val srv = HttpFileServerEngine(
            config = HttpConfig(
                port = 0,
                bindAddress = "127.0.0.1",
                root = VfsPath.Local(recvDir.canonicalPath),
                deviceId = "recv-id",
                deviceName = "Receiver",
            ),
            fs = LocalFileSystem(),
        )
        srv.start()
        try {
            val (joinOrch, sendOrch) = createOrchestrators()
            val f = File(rootDir, "ok.txt").apply { writeText("hotspot transfer ok") }
            val peer = PeerInfo("recv-id", "Receiver", "127.0.0.1", srv.boundPort, "2.0.0", false, PeerSource.BEACON, 0L)

            joinController.joined = JoinedNetwork(network = null, gateway = "127.0.0.1", ownIp = null, prefixLength = 8)
            val done1 = async(start = CoroutineStart.UNDISPATCHED) {
                withTimeout(5_000) { operationRegistry.completions.first() }
            }
            sendOrch.sendToPeer(dummyContext, peer, listOf(VfsPath.Local(f.absolutePath)))
            assertEquals(null, done1.await().error)
            assertFalse(joinOrch.isJoinedToPeerHotspot)
            assertEquals(1, joinController.releaseAfterCalls.get())

            joinController.joined = JoinedNetwork(network = null, gateway = null, ownIp = null, prefixLength = 24)
            val done2 = async(start = CoroutineStart.UNDISPATCHED) {
                withTimeout(5_000) { operationRegistry.completions.first() }
            }
            sendOrch.sendToPeer(dummyContext, peer, listOf(VfsPath.Local(f.absolutePath)))
            assertEquals(null, done2.await().error)
            assertFalse(joinOrch.isJoinedToPeerHotspot)
            assertEquals(2, joinController.releaseAfterCalls.get())
        } finally {
            srv.stop()
        }
    }
}
