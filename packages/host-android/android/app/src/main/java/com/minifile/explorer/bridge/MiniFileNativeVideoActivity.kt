package com.minifile.explorer.bridge

import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.media.MediaPlayer
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.view.Gravity
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.SeekBar
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import com.minifile.explorer.MiniFileApplication
import com.minifile.explorer.core.gallery.TimelineBuilder
import com.minifile.explorer.core.i18n.AppI18n
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.icloud.ICLOUD_USER_AGENT
import com.minifile.explorer.core.vfs.VfsPath
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * R2-1 pure-View native video player (`MediaPlayer` + `SurfaceView`, ZERO Jetpack Compose).
 * Supports `VfsPath.Local`, `VfsPath.Saf`, and `VfsPath.ICloud` (signed CDN URL + `User-Agent`
 * with ZERO session cookies, preserving B7 security invariant).
 */
class MiniFileNativeVideoActivity : AppCompatActivity() {

    companion object {
        const val EXTRA_VFS_PATH = "vfs_path"

        fun createIntent(context: Context, serializedPath: String): Intent =
            Intent(context, MiniFileNativeVideoActivity::class.java).apply {
                putExtra(EXTRA_VFS_PATH, serializedPath)
            }
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var mediaPlayer: MediaPlayer? = null
    private var isPlaying = false
    private var durationMs = 1L
    private var userSeeking = false

    private lateinit var surfaceView: SurfaceView
    private lateinit var surfaceFrame: FrameLayout
    private lateinit var playPauseBtn: Button
    private lateinit var seekBar: SeekBar
    private lateinit var posText: TextView
    private lateinit var durText: TextView
    private lateinit var errorText: TextView

    private val progressTicker = object : Runnable {
        override fun run() {
            val mp = mediaPlayer
            if (mp != null && !userSeeking) {
                runCatching {
                    val pos = mp.currentPosition.toLong().coerceAtLeast(0L)
                    posText.text = TimelineBuilder.formatDuration(pos)
                    val frac = ((pos * 1000L) / durationMs.coerceAtLeast(1L)).toInt().coerceIn(0, 1000)
                    seekBar.progress = frac
                }
            }
            mainHandler.postDelayed(this, 250L)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val rawPath = intent.getStringExtra(EXTRA_VFS_PATH)
        val vfsPath = rawPath?.let { runCatching { VfsPath.parse(it) }.getOrNull() }
        if (vfsPath == null) {
            finish()
            return
        }

        val s = AppI18n.current()
        val root = FrameLayout(this).apply { setBackgroundColor(Color.BLACK) }

        surfaceFrame = FrameLayout(this)
        surfaceView = SurfaceView(this)
        surfaceFrame.addView(
            surfaceView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
                Gravity.CENTER,
            ),
        )
        root.addView(
            surfaceFrame,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )

        errorText = TextView(this).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            gravity = Gravity.CENTER
            visibility = TextView.GONE
            setPadding(dp(24), dp(24), dp(24), dp(24))
        }
        root.addView(
            errorText,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER,
            ),
        )

        // Top bar
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.parseColor("#AA000000"))
            setPadding(dp(16), dp(36), dp(12), dp(12))
        }
        val titleView = TextView(this).apply {
            text = vfsPath.displayName
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            maxLines = 1
        }
        topBar.addView(titleView, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val closeBtn = Button(this).apply {
            text = s[Str.CLOSE]
            setTextColor(Color.WHITE)
            setBackgroundColor(Color.TRANSPARENT)
            setOnClickListener { finish() }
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

        // Bottom controls
        val bottomBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.parseColor("#AA000000"))
            setPadding(dp(12), dp(10), dp(16), dp(28))
        }
        playPauseBtn = Button(this).apply {
            text = s[Str.GALLERY_PAUSE_VIDEO]
            setTextColor(Color.WHITE)
            setBackgroundColor(Color.TRANSPARENT)
            setOnClickListener { togglePlayPause() }
        }
        bottomBar.addView(playPauseBtn)

        posText = TextView(this).apply {
            text = "0:00"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setPadding(dp(6), 0, dp(6), 0)
        }
        bottomBar.addView(posText)

        seekBar = SeekBar(this).apply {
            max = 1000
            setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                override fun onProgressChanged(sb: SeekBar?, progress: Int, fromUser: Boolean) {
                    if (fromUser) {
                        val targetMs = (progress.toLong() * durationMs) / 1000L
                        posText.text = TimelineBuilder.formatDuration(targetMs)
                    }
                }

                override fun onStartTrackingTouch(sb: SeekBar?) {
                    userSeeking = true
                }

                override fun onStopTrackingTouch(sb: SeekBar?) {
                    userSeeking = false
                    val progress = sb?.progress ?: 0
                    val targetMs = (progress.toLong() * durationMs) / 1000L
                    mediaPlayer?.let { mp ->
                        runCatching { mp.seekTo(targetMs, MediaPlayer.SEEK_CLOSEST) }
                    }
                }
            })
        }
        bottomBar.addView(seekBar, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))

        durText = TextView(this).apply {
            text = "0:00"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setPadding(dp(6), 0, 0, 0)
        }
        bottomBar.addView(durText)

        root.addView(
            bottomBar,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM,
            ),
        )
        setContentView(root)

        surfaceView.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) {
                preparePlayback(holder, vfsPath)
            }

            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = Unit

            override fun surfaceDestroyed(holder: SurfaceHolder) {
                releasePlayer()
            }
        })
    }

    private fun preparePlayback(holder: SurfaceHolder, vfsPath: VfsPath) {
        val container = (application as MiniFileApplication).container
        scope.launch {
            val resolvedICloudUrl = if (vfsPath is VfsPath.ICloud) {
                withContext(Dispatchers.IO) {
                    runCatching { container.icloudFileSystem.resolveStreamUrl(vfsPath) }.getOrNull()
                }
            } else {
                null
            }
            if (isFinishing || isDestroyed) return@launch

            val mp = MediaPlayer()
            runCatching {
                when (vfsPath) {
                    is VfsPath.Local -> mp.setDataSource(vfsPath.normalized)
                    is VfsPath.Saf -> mp.setDataSource(this@MiniFileNativeVideoActivity, container.safFileSystem.buildDocumentUri(vfsPath))
                    is VfsPath.ICloud -> {
                        val url = resolvedICloudUrl ?: throw IllegalStateException("Missing iCloud stream URL")
                        // Security (B7): NEVER pass session cookies to MediaPlayer; signed CDN URL + User-Agent only.
                        mp.setDataSource(
                            this@MiniFileNativeVideoActivity,
                            Uri.parse(url),
                            mapOf("User-Agent" to ICLOUD_USER_AGENT),
                        )
                    }
                    else -> throw UnsupportedOperationException("Unsupported video source")
                }
                mp.setDisplay(holder)
                mp.setOnVideoSizeChangedListener { _, vw, vh -> applyVideoAspect(vw, vh) }
                mp.setOnPreparedListener { ready ->
                    durationMs = ready.duration.toLong().coerceAtLeast(1L)
                    durText.text = TimelineBuilder.formatDuration(durationMs)
                    applyVideoAspect(ready.videoWidth, ready.videoHeight)
                    ready.start()
                    isPlaying = true
                    playPauseBtn.text = AppI18n.current()[Str.GALLERY_PAUSE_VIDEO]
                    mainHandler.removeCallbacks(progressTicker)
                    mainHandler.post(progressTicker)
                }
                mp.setOnCompletionListener {
                    isPlaying = false
                    playPauseBtn.text = AppI18n.current()[Str.GALLERY_PLAY_VIDEO]
                    seekBar.progress = 1000
                    posText.text = TimelineBuilder.formatDuration(durationMs)
                }
                mp.setOnErrorListener { _, _, _ ->
                    showError("Unable to play video")
                    true
                }
                mp.prepareAsync()
                mediaPlayer = mp
            }.onFailure { err ->
                runCatching { mp.release() }
                showError(err.message ?: "Unable to play video")
            }
        }
    }

    private fun applyVideoAspect(videoW: Int, videoH: Int) {
        if (videoW <= 0 || videoH <= 0) return
        val parentW = surfaceFrame.width
        val parentH = surfaceFrame.height
        if (parentW <= 0 || parentH <= 0) return
        val videoRatio = videoW.toFloat() / videoH.toFloat()
        val parentRatio = parentW.toFloat() / parentH.toFloat()
        val (targetW, targetH) = if (videoRatio > parentRatio) {
            parentW to (parentW / videoRatio).toInt()
        } else {
            (parentH * videoRatio).toInt() to parentH
        }
        surfaceView.layoutParams = FrameLayout.LayoutParams(targetW, targetH, Gravity.CENTER)
    }

    private fun togglePlayPause() {
        val mp = mediaPlayer ?: return
        runCatching {
            if (mp.isPlaying) {
                mp.pause()
                isPlaying = false
                playPauseBtn.text = AppI18n.current()[Str.GALLERY_PLAY_VIDEO]
            } else {
                mp.start()
                isPlaying = true
                playPauseBtn.text = AppI18n.current()[Str.GALLERY_PAUSE_VIDEO]
            }
        }
    }

    private fun showError(msg: String) {
        isPlaying = false
        errorText.text = msg
        errorText.visibility = TextView.VISIBLE
    }

    private fun releasePlayer() {
        mainHandler.removeCallbacks(progressTicker)
        runCatching { mediaPlayer?.release() }
        mediaPlayer = null
        isPlaying = false
    }

    override fun onDestroy() {
        releasePlayer()
        scope.cancel()
        super.onDestroy()
    }

    private fun dp(value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), resources.displayMetrics).toInt()
}
