package com.minifile.explorer.bridge

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.ImageFormat
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.graphics.drawable.GradientDrawable
import android.hardware.camera2.CameraAccessException
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraMetadata
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.media.Image
import android.media.ImageReader
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.util.Size
import android.util.TypedValue
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.RequiresApi
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.qr.QrDecoder
import java.util.concurrent.Executor
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Pure Android View + Camera2 offline QR scanner modal (ZERO Jetpack Compose, zero third-party deps).
 * Returns `EXTRA_STATUS` (`"SCANNED" | "MANUAL" | "CANCELLED"`) and optional `EXTRA_RAW_TEXT`.
 */
class MiniFileQrScannerActivity : AppCompatActivity() {

    companion object {
        const val EXTRA_TITLE = "title"
        const val EXTRA_STATUS = "status"
        const val EXTRA_RAW_TEXT = "rawText"

        const val STATUS_SCANNED = "SCANNED"
        const val STATUS_MANUAL = "MANUAL"
        const val STATUS_CANCELLED = "CANCELLED"

        fun createIntent(context: Context, title: String?): Intent =
            Intent(context, MiniFileQrScannerActivity::class.java).apply {
                if (!title.isNullOrBlank()) putExtra(EXTRA_TITLE, title)
            }
    }

    private val delivered = AtomicBoolean(false)
    private var controller: Camera2QrController? = null
    private var torchButton: Button? = null
    private var statusText: TextView? = null
    private var torchOn = false

    private val cameraPermLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { granted ->
        if (granted) {
            attachCamera()
        } else {
            finishWithStatus(STATUS_MANUAL, null)
        }
    }

    private lateinit var textureView: TextureView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val s = AppI18n.current()
        val title = intent.getStringExtra(EXTRA_TITLE)?.takeIf { it.isNotBlank() }
            ?: s[Str.SCAN_QR_TO_JOIN]

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
        }

        textureView = TextureView(this)
        root.addView(
            textureView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )

        // Centered viewfinder frame
        val framePx = dp(240)
        val viewfinder = View(this).apply {
            background = GradientDrawable().apply {
                setColor(Color.TRANSPARENT)
                setStroke(dp(2), Color.parseColor("#B0C6FF"))
                cornerRadius = dp(20).toFloat()
            }
        }
        root.addView(
            viewfinder,
            FrameLayout.LayoutParams(framePx, framePx, Gravity.CENTER),
        )

        // Top bar: title + Close
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.parseColor("#AA16181D"))
            setPadding(dp(16), dp(40), dp(12), dp(12))
        }
        val titleView = TextView(this).apply {
            text = title
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 17f)
        }
        topBar.addView(titleView, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val closeBtn = Button(this).apply {
            text = s[Str.CLOSE]
            setTextColor(Color.WHITE)
            setBackgroundColor(Color.TRANSPARENT)
            setOnClickListener { finishWithStatus(STATUS_CANCELLED, null) }
        }
        topBar.addView(closeBtn)
        root.addView(
            topBar,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP,
            ),
        )

        // Bottom bar: hint + Torch + Manual Entry
        val bottomBar = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setBackgroundColor(Color.parseColor("#CC16181D"))
            setPadding(dp(20), dp(14), dp(20), dp(32))
        }
        val hintView = TextView(this).apply {
            text = s[Str.QR_CAMERA_HINT]
            setTextColor(Color.parseColor("#C5C6D0"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            gravity = Gravity.CENTER
        }
        statusText = hintView
        bottomBar.addView(hintView)

        val btnRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            setPadding(0, dp(12), 0, 0)
        }
        val torchBtn = Button(this).apply {
            text = s[Str.TURN_ON_FLASHLIGHT]
            visibility = View.GONE
            setOnClickListener {
                torchOn = !torchOn
                text = if (torchOn) s[Str.TURN_OFF_FLASHLIGHT] else s[Str.TURN_ON_FLASHLIGHT]
                controller?.setTorch(torchOn)
            }
        }
        torchButton = torchBtn
        btnRow.addView(torchBtn)

        val manualBtn = Button(this).apply {
            text = s[Str.ENTER_MANUALLY]
            setOnClickListener { finishWithStatus(STATUS_MANUAL, null) }
        }
        btnRow.addView(manualBtn)
        bottomBar.addView(btnRow)

        root.addView(
            bottomBar,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM,
            ),
        )

        setContentView(root)

        val hasCamera = packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)
        if (!hasCamera) {
            finishWithStatus(STATUS_MANUAL, null)
            return
        }

        if (ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            attachCamera()
        } else {
            cameraPermLauncher.launch(Manifest.permission.CAMERA)
        }
    }

    private fun attachCamera() {
        val ctrl = Camera2QrController(
            context = applicationContext,
            windowManager = windowManager,
            onDecoded = { decoded ->
                if (delivered.compareAndSet(false, true)) {
                    textureView.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                    finishWithStatus(STATUS_SCANNED, decoded)
                }
            },
            onError = { msg ->
                statusText?.text = msg
                finishWithStatus(STATUS_MANUAL, null)
            },
            onTorchAvailable = { available ->
                torchButton?.visibility = if (available) View.VISIBLE else View.GONE
            },
        )
        controller = ctrl
        ctrl.attach(textureView)
    }

    private fun finishWithStatus(status: String, rawText: String?) {
        val data = Intent().apply {
            putExtra(EXTRA_STATUS, status)
            if (rawText != null) putExtra(EXTRA_RAW_TEXT, rawText)
        }
        setResult(Activity.RESULT_OK, data)
        finish()
    }

    override fun onDestroy() {
        controller?.release()
        controller = null
        super.onDestroy()
    }

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), resources.displayMetrics).toInt()
}

private class Camera2QrController(
    private val context: Context,
    private val windowManager: WindowManager,
    private val onDecoded: (String) -> Unit,
    private val onError: (String) -> Unit,
    private val onTorchAvailable: (Boolean) -> Unit,
) : TextureView.SurfaceTextureListener {

    private val lock = Any()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val cameraThread = HandlerThread("QrCamera").apply { start() }
    private val cameraHandler = Handler(cameraThread.looper)
    private val decodeExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "QrDecode").apply { isDaemon = true }
    }

    private val closed = AtomicBoolean(false)
    private val decoding = AtomicBoolean(false)
    private val resultDelivered = AtomicBoolean(false)

    private var textureView: TextureView? = null
    private var cameraDevice: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var imageReader: ImageReader? = null
    private var previewSurface: Surface? = null
    private var previewSize: Size? = null
    private var sensorOrientation = 90
    private var afMode = CaptureRequest.CONTROL_AF_MODE_OFF
    private var flashSupported = false
    private var torchRequested = false
    private var opening = false
    private var frameCounter = 0L
    private var lumBuffer = ByteArray(0)

    fun attach(view: TextureView) {
        textureView = view
        view.surfaceTextureListener = this
        if (view.isAvailable) {
            view.surfaceTexture?.let { startCamera(it, view.width, view.height) }
        }
    }

    fun setTorch(on: Boolean) {
        if (closed.get()) return
        cameraHandler.post {
            synchronized(lock) {
                torchRequested = on
                if (!closed.get()) updateRepeatingRequestLocked()
            }
        }
    }

    fun release() {
        if (!closed.compareAndSet(false, true)) return
        synchronized(lock) { closeCameraLocked() }
        textureView?.surfaceTextureListener = null
        textureView = null
        cameraThread.quitSafely()
        decodeExecutor.shutdownNow()
    }

    override fun onSurfaceTextureAvailable(surface: SurfaceTexture, width: Int, height: Int) {
        startCamera(surface, width, height)
    }

    override fun onSurfaceTextureSizeChanged(surface: SurfaceTexture, width: Int, height: Int) {
        applyTransform(width, height)
    }

    override fun onSurfaceTextureDestroyed(surface: SurfaceTexture): Boolean {
        synchronized(lock) { closeCameraLocked() }
        return true
    }

    override fun onSurfaceTextureUpdated(surface: SurfaceTexture) = Unit

    private fun startCamera(surfaceTexture: SurfaceTexture, viewWidth: Int, viewHeight: Int) {
        if (closed.get() || viewWidth <= 0 || viewHeight <= 0) return
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            postError(AppI18n.current()[Str.QR_CAMERA_DENIED])
            return
        }
        val manager = context.getSystemService(Context.CAMERA_SERVICE) as? CameraManager
        if (manager == null) {
            postError(AppI18n.current()[Str.QR_CAMERA_UNAVAILABLE])
            return
        }
        try {
            val cameraId = pickBackCamera(manager) ?: run {
                postError(AppI18n.current()[Str.QR_NO_CAMERA])
                return
            }
            val chars = manager.getCameraCharacteristics(cameraId)
            val map = chars.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) ?: run {
                postError(AppI18n.current()[Str.QR_CAMERA_UNAVAILABLE])
                return
            }
            val sensor = chars.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
            val displayRotation = displayRotationDegrees()
            val preview = choosePreviewSize(
                map.getOutputSizes(SurfaceTexture::class.java),
                viewWidth,
                viewHeight,
                sensor,
                displayRotation,
            )
            val analysis = chooseAnalysisSize(map.getOutputSizes(ImageFormat.YUV_420_888))
            if (preview == null || analysis == null) {
                postError(AppI18n.current()[Str.QR_CAMERA_UNAVAILABLE])
                return
            }
            val afModes = chars.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES) ?: IntArray(0)
            val flash = chars.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true

            synchronized(lock) {
                if (closed.get() || opening || cameraDevice != null) return
                sensorOrientation = sensor
                previewSize = preview
                flashSupported = flash
                afMode = when {
                    CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE in afModes ->
                        CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE
                    CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO in afModes ->
                        CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO
                    else -> CaptureRequest.CONTROL_AF_MODE_OFF
                }
                surfaceTexture.setDefaultBufferSize(preview.width, preview.height)
                previewSurface = Surface(surfaceTexture)
                imageReader = ImageReader.newInstance(
                    analysis.width,
                    analysis.height,
                    ImageFormat.YUV_420_888,
                    2,
                ).also { it.setOnImageAvailableListener(::onImageAvailable, cameraHandler) }
                opening = true
            }
            mainHandler.post { if (!closed.get()) onTorchAvailable(flash) }
            applyTransform(viewWidth, viewHeight)
            openCameraChecked(manager, cameraId)
        } catch (_: CameraAccessException) {
            failAndClose(AppI18n.current()[Str.QR_CAMERA_UNAVAILABLE])
        } catch (_: SecurityException) {
            failAndClose(AppI18n.current()[Str.QR_CAMERA_DENIED])
        } catch (_: RuntimeException) {
            failAndClose(AppI18n.current()[Str.QR_CAMERA_UNAVAILABLE])
        }
    }

    @SuppressLint("MissingPermission")
    private fun openCameraChecked(manager: CameraManager, cameraId: String) {
        manager.openCamera(cameraId, deviceCallback, cameraHandler)
    }

    private val deviceCallback = object : CameraDevice.StateCallback() {
        override fun onOpened(camera: CameraDevice) {
            synchronized(lock) {
                opening = false
                if (closed.get() || previewSurface == null || imageReader == null) {
                    camera.close()
                    return
                }
                cameraDevice = camera
                try {
                    createSessionLocked(camera)
                } catch (_: Exception) {
                    closeCameraLocked()
                    postError(AppI18n.current()[Str.QR_CAMERA_UNAVAILABLE])
                }
            }
        }

        override fun onDisconnected(camera: CameraDevice) {
            synchronized(lock) {
                opening = false
                camera.close()
                if (cameraDevice === camera) closeCameraLocked()
            }
        }

        override fun onError(camera: CameraDevice, error: Int) {
            synchronized(lock) {
                opening = false
                camera.close()
                if (cameraDevice === camera) closeCameraLocked()
            }
            postError(
                if (error == ERROR_CAMERA_IN_USE || error == ERROR_MAX_CAMERAS_IN_USE) {
                    AppI18n.current()[Str.QR_CAMERA_IN_USE]
                } else {
                    AppI18n.current()[Str.QR_CAMERA_UNAVAILABLE]
                },
            )
        }
    }

    private val sessionCallback = object : CameraCaptureSession.StateCallback() {
        override fun onConfigured(captureSession: CameraCaptureSession) {
            synchronized(lock) {
                if (closed.get() || cameraDevice == null) {
                    captureSession.close()
                    return
                }
                session = captureSession
                updateRepeatingRequestLocked()
            }
        }

        override fun onConfigureFailed(captureSession: CameraCaptureSession) {
            synchronized(lock) { closeCameraLocked() }
            postError(AppI18n.current()[Str.QR_CAMERA_UNAVAILABLE])
        }
    }

    private fun createSessionLocked(camera: CameraDevice) {
        val targets = listOfNotNull(previewSurface, imageReader?.surface)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            createSessionApi28(camera, targets)
        } else {
            @Suppress("DEPRECATION")
            camera.createCaptureSession(targets, sessionCallback, cameraHandler)
        }
    }

    @RequiresApi(Build.VERSION_CODES.P)
    private fun createSessionApi28(camera: CameraDevice, targets: List<Surface>) {
        val executor = Executor { command -> cameraHandler.post(command) }
        val config = SessionConfiguration(
            SessionConfiguration.SESSION_REGULAR,
            targets.map { OutputConfiguration(it) },
            executor,
            sessionCallback,
        )
        camera.createCaptureSession(config)
    }

    private fun updateRepeatingRequestLocked() {
        val camera = cameraDevice ?: return
        val captureSession = session ?: return
        val preview = previewSurface ?: return
        val reader = imageReader ?: return
        runCatching {
            val builder = camera.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW)
            builder.addTarget(preview)
            builder.addTarget(reader.surface)
            builder.set(CaptureRequest.CONTROL_MODE, CameraMetadata.CONTROL_MODE_AUTO)
            builder.set(CaptureRequest.CONTROL_AF_MODE, afMode)
            builder.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON)
            builder.set(
                CaptureRequest.FLASH_MODE,
                if (flashSupported && torchRequested) CaptureRequest.FLASH_MODE_TORCH else CaptureRequest.FLASH_MODE_OFF,
            )
            captureSession.setRepeatingRequest(builder.build(), null, cameraHandler)
        }
    }

    private fun closeCameraLocked() {
        runCatching { session?.close() }
        session = null
        cameraDevice?.close()
        cameraDevice = null
        imageReader?.close()
        imageReader = null
        previewSurface?.release()
        previewSurface = null
    }

    private fun failAndClose(message: String) {
        synchronized(lock) {
            opening = false
            closeCameraLocked()
        }
        postError(message)
    }

    private fun postError(message: String) {
        mainHandler.post { if (!closed.get()) onError(message) }
    }

    private fun onImageAvailable(reader: ImageReader) {
        val image = runCatching { reader.acquireLatestImage() }.getOrNull() ?: return
        try {
            frameCounter++
            if (closed.get() || resultDelivered.get() || frameCounter % 2L != 0L) return
            if (!decoding.compareAndSet(false, true)) return
            val width = image.width
            val height = image.height
            if (lumBuffer.size != width * height) lumBuffer = ByteArray(width * height)
            val lum = lumBuffer
            val copied = runCatching { copyLuminance(image, lum, width, height) }.getOrDefault(false)
            if (!copied) {
                decoding.set(false)
                return
            }
            try {
                decodeExecutor.execute { decodeFrame(lum, width, height) }
            } catch (_: RejectedExecutionException) {
                decoding.set(false)
            }
        } finally {
            image.close()
        }
    }

    private fun decodeFrame(lum: ByteArray, width: Int, height: Int) {
        try {
            if (closed.get() || resultDelivered.get()) return
            val text = runCatching { QrDecoder.decode(lum, width, height) }.getOrNull()
            if (text != null && resultDelivered.compareAndSet(false, true)) {
                mainHandler.post { if (!closed.get()) onDecoded(text) }
            }
        } finally {
            decoding.set(false)
        }
    }

    private fun applyTransform(viewWidth: Int, viewHeight: Int) {
        val view = textureView ?: return
        val size = synchronized(lock) { previewSize } ?: return
        if (viewWidth <= 0 || viewHeight <= 0) return
        val matrix = computeCenterCropTransform(
            viewWidth.toFloat(),
            viewHeight.toFloat(),
            size,
            sensorOrientation,
            displayRotationDegrees(),
        )
        mainHandler.post { if (!closed.get()) view.setTransform(matrix) }
    }

    private fun displayRotationDegrees(): Int {
        @Suppress("DEPRECATION")
        val rot = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            context.display?.rotation ?: windowManager.defaultDisplay?.rotation ?: Surface.ROTATION_0
        } else {
            windowManager.defaultDisplay?.rotation ?: Surface.ROTATION_0
        }
        return when (rot) {
            Surface.ROTATION_90 -> 90
            Surface.ROTATION_180 -> 180
            Surface.ROTATION_270 -> 270
            else -> 0
        }
    }

    private fun pickBackCamera(manager: CameraManager): String? {
        val ids = manager.cameraIdList
        return ids.firstOrNull { id ->
            manager.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING) ==
                CameraCharacteristics.LENS_FACING_BACK
        } ?: ids.firstOrNull()
    }

    private fun choosePreviewSize(
        sizes: Array<Size>?,
        viewW: Int,
        viewH: Int,
        sensor: Int,
        displayRot: Int,
    ): Size? {
        val list = sizes?.takeIf { it.isNotEmpty() } ?: return null
        val swapped = ((sensor - displayRot + 360) % 180) == 90
        val targetW = if (swapped) viewH else viewW
        val targetH = if (swapped) viewW else viewH
        val targetRatio = targetW.toFloat() / targetH.coerceAtLeast(1).toFloat()
        return list.minByOrNull { s ->
            val ratio = s.width.toFloat() / s.height.coerceAtLeast(1).toFloat()
            val areaPenalty = abs(s.width * s.height - 1280 * 720) / 1_000_000f
            abs(ratio - targetRatio) * 10f + areaPenalty
        }
    }

    private fun chooseAnalysisSize(sizes: Array<Size>?): Size? {
        val list = sizes?.takeIf { it.isNotEmpty() } ?: return null
        return list.filter { max(it.width, it.height) in 640..1280 }
            .minByOrNull { abs(max(it.width, it.height) - 960) }
            ?: list.minByOrNull { abs(max(it.width, it.height) - 960) }
    }

    private fun copyLuminance(image: Image, dst: ByteArray, width: Int, height: Int): Boolean {
        val plane = image.planes.firstOrNull() ?: return false
        val buf = plane.buffer
        val rowStride = plane.rowStride
        val pixelStride = plane.pixelStride
        if (pixelStride == 1 && rowStride == width) {
            buf.get(dst, 0, width * height)
            return true
        }
        val row = ByteArray(rowStride)
        for (y in 0 until height) {
            val remaining = min(rowStride, buf.remaining())
            buf.get(row, 0, remaining)
            val dstRow = y * width
            if (pixelStride == 1) {
                System.arraycopy(row, 0, dst, dstRow, width)
            } else {
                for (x in 0 until width) {
                    dst[dstRow + x] = row[x * pixelStride]
                }
            }
        }
        return true
    }

    private fun computeCenterCropTransform(
        viewW: Float,
        viewH: Float,
        bufferSize: Size,
        sensor: Int,
        displayRot: Int,
    ): Matrix {
        val matrix = Matrix()
        val cx = viewW / 2f
        val cy = viewH / 2f
        val rotation = (sensor - displayRot + 360) % 360
        val swapped = rotation == 90 || rotation == 270
        val bufW = (if (swapped) bufferSize.height else bufferSize.width).toFloat()
        val bufH = (if (swapped) bufferSize.width else bufferSize.height).toFloat()
        val scale = max(viewW / bufW, viewH / bufH)
        matrix.postScale((bufW * scale) / viewW, (bufH * scale) / viewH, cx, cy)
        if (displayRot != 0) {
            matrix.postRotate(-displayRot.toFloat(), cx, cy)
        }
        return matrix
    }
}
