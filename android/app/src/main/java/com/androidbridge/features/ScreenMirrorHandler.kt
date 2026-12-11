package com.androidbridge.features

import android.Manifest
import android.content.ComponentCallbacks2
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.view.Surface
import android.view.WindowManager
import com.androidbridge.service.BridgeAccessibilityService
import com.androidbridge.shared.BridgePrefs
import com.androidbridge.shared.Feature
import com.androidbridge.shared.Packet
import com.google.gson.JsonObject
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.io.File
import java.nio.ByteBuffer

/**
 * Screen mirror — Android side.
 *
 * - Stores MediaProjection token in BridgePrefs after first grant and restores on
 *   subsequent starts; if expired/missing, sends `mirror_permission_needed` and prompts.
 * - Registers ComponentCallbacks2 to restart capture cleanly on orientation change
 *   and send `{"type":"video_rotation","width":<w>,"height":<h>,"degrees":<deg>}`.
 * - Encodes H.264 24fps, 2.5Mbps, max 1280x720, KEY_COMPLEXITY=0, with frame-rate pacing
 *   and low-power flush support to reduce device heating.
 * - Captures system audio (API 29+) at 44100Hz stereo 16-bit PCM (4096-byte chunks tagged "AUD0").
 * - Handles tap, swipe, key events, Samsung DeX toggle, and drag-file requests.
 */
class ScreenMirrorHandler(
    private val context: Context,
    private val sink: Packet.Sink,
    private val enabled: () -> Boolean,
    private val onStopped: () -> Unit,
    private val onRequestCapturePermission: () -> Unit,
    private val onSendDraggedFile: (File) -> Unit,
) {
    companion object {
        private const val TAG = "AndroidBridge/mirror"
        private const val MIME = MediaFormat.MIMETYPE_VIDEO_AVC
        private const val FRAME_RATE = 24
        private const val BIT_RATE = 2_500_000
        private const val I_FRAME_INTERVAL = 2
        private const val FRAME_INTERVAL_MS = 1000L / FRAME_RATE

        private const val MAX_LONG_EDGE = 1280
        private const val MAX_SHORT_EDGE = 720
        private const val LENGTH_HEADER_BYTES = 4

        private const val AUDIO_SAMPLE_RATE = 44_100
        private const val AUDIO_CHANNELS = 2
        private const val AUDIO_CHUNK_BYTES = 4096
        private val AUDIO_MAGIC = byteArrayOf(0x41, 0x55, 0x44, 0x30) // "AUD0"
    }

    private var codec: MediaCodec? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var projection: MediaProjection? = null
    private var encodeThread: HandlerThread? = null
    private var encodeHandler: Handler? = null

    private val audioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var mirrorAudioRecord: AudioRecord? = null
    private var mirrorAudioJob: Job? = null

    @Volatile
    private var running = false

    @Volatile
    private var pausedLowPower = false

    @Volatile
    private var lastFrameSentAt = 0L

    @Volatile
    private var lastRotationDegrees = -1

    private var componentCallbacksRegistered = false

    private val componentCallbacks = object : ComponentCallbacks2 {
        override fun onConfigurationChanged(newConfig: Configuration) {
            if (!running) return
            val deg = currentDisplayRotationDegrees()
            if (deg != lastRotationDegrees) {
                restartCapture()
            }
        }

        @Deprecated("Deprecated in Java")
        override fun onLowMemory() = Unit

        override fun onTrimMemory(level: Int) = Unit
    }

    fun isRunning(): Boolean = running

    /** Starts capture from a granted MediaProjection token and persists it in BridgePrefs. */
    fun start(resultCode: Int, resultData: Intent): Boolean {
        if (running) return true
        if (!enabled()) {
            Log.w(TAG, "screen mirror toggle is off")
            return false
        }

        val manager = context.getSystemService(Context.MEDIA_PROJECTION_SERVICE)
            as MediaProjectionManager
        val mediaProjection = try {
            manager.getMediaProjection(resultCode, resultData)
        } catch (t: Throwable) {
            Log.w(TAG, "getMediaProjection failed: ${t.message}")
            BridgePrefs.clearProjectionToken(context)
            return false
        } ?: run {
            Log.w(TAG, "getMediaProjection returned null")
            BridgePrefs.clearProjectionToken(context)
            return false
        }

        BridgePrefs.storeProjectionToken(context, resultCode, resultData)

        val thread = HandlerThread("bridge-encode").apply { start() }
        encodeThread = thread
        encodeHandler = Handler(thread.looper)
        projection = mediaProjection
        pausedLowPower = false

        mediaProjection.registerCallback(
            object : MediaProjection.Callback() {
                override fun onStop() {
                    stop()
                    onStopped()
                }
            },
            encodeHandler,
        )

        if (!componentCallbacksRegistered) {
            context.applicationContext.registerComponentCallbacks(componentCallbacks)
            componentCallbacksRegistered = true
        }

        return try {
            val (width, height) = configureCodecAndDisplay(mediaProjection)
            running = true
            startSystemAudioCapture(mediaProjection)
            lastRotationDegrees = currentDisplayRotationDegrees()
            Log.i(TAG, "mirroring at ${width}x$height @ ${FRAME_RATE}fps")
            true
        } catch (t: Throwable) {
            Log.w(TAG, "start failed: ${t.message}")
            stop()
            false
        }
    }

    private fun configureCodecAndDisplay(mediaProjection: MediaProjection): Pair<Int, Int> {
        val (width, height) = targetSize()
        val dpi = context.resources.displayMetrics.densityDpi

        val format = MediaFormat.createVideoFormat(MIME, width, height).apply {
            setInteger(
                MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface,
            )
            setInteger(MediaFormat.KEY_BIT_RATE, BIT_RATE)
            setInteger(MediaFormat.KEY_FRAME_RATE, FRAME_RATE)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, I_FRAME_INTERVAL)
            setInteger(
                MediaFormat.KEY_PROFILE,
                MediaCodecInfo.CodecProfileLevel.AVCProfileBaseline,
            )
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                setInteger(
                    MediaFormat.KEY_LEVEL,
                    MediaCodecInfo.CodecProfileLevel.AVCLevel41,
                )
            }
            setInteger(MediaFormat.KEY_COMPLEXITY, 0)
        }

        val encoder = MediaCodec.createEncoderByType(MIME)
        encoder.setCallback(codecCallback, encodeHandler)
        encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        val inputSurface = encoder.createInputSurface()
        encoder.start()
        codec = encoder

        virtualDisplay = mediaProjection.createVirtualDisplay(
            "AndroidBridge",
            width,
            height,
            dpi,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
            inputSurface,
            null,
            encodeHandler,
        )
        return Pair(width, height)
    }

    /** Restarts codec + virtual display for a new orientation without re-requesting permission. */
    private fun restartCapture() {
        val mediaProjection = projection ?: return
        val handler = encodeHandler ?: return
        handler.post {
            if (!running) return@post
            try {
                virtualDisplay?.release()
                virtualDisplay = null
                codec?.stop()
                codec?.release()
                codec = null

                val (newW, newH) = configureCodecAndDisplay(mediaProjection)
                val degrees = currentDisplayRotationDegrees()
                lastRotationDegrees = degrees
                sink.sendPacket(
                    Packet.build(
                        Packet.TYPE to Packet.VIDEO_ROTATION,
                        "width" to newW,
                        "height" to newH,
                        "degrees" to degrees,
                    ),
                )
                Log.i(TAG, "restarted mirror for rotation=$degrees (${newW}x$newH)")
            } catch (t: Throwable) {
                Log.w(TAG, "restartCapture failed: ${t.message}")
            }
        }
    }

    /** Called when Mac requests `mirror_start`. Restores stored token or notifies Mac & prompts. */
    fun handleMirrorStart() {
        if (running) return
        val stored = BridgePrefs.projectionToken(context)
        if (stored != null) {
            val started = start(stored.first, stored.second)
            if (started) return
        }
        sink.sendPacket(Packet.build(Packet.TYPE to Packet.MIRROR_PERMISSION_NEEDED))
        onRequestCapturePermission()
    }

    fun onConfigurationChanged(newConfig: Configuration) {
        componentCallbacks.onConfigurationChanged(newConfig)
    }

    /** Low-power idle pause: flushes codec on encode thread to stop frame encoding. */
    fun pauseForLowPower() {
        if (!running || pausedLowPower) return
        pausedLowPower = true
        encodeHandler?.post {
            try {
                codec?.flush()
                Log.i(TAG, "paused mirror codec for low-power mode")
            } catch (_: Throwable) {
            }
        }
    }

    fun resumeFromLowPower() {
        if (!pausedLowPower) return
        pausedLowPower = false
        encodeHandler?.post {
            try {
                codec?.start()
                Log.i(TAG, "resumed mirror codec from low-power mode")
            } catch (_: Throwable) {
            }
        }
    }

    private fun currentDisplayRotationDegrees(): Int {
        val rotation = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val dm = context.getSystemService(DisplayManager::class.java)
            dm?.getDisplay(android.view.Display.DEFAULT_DISPLAY)?.rotation ?: Surface.ROTATION_0
        } else {
            @Suppress("DEPRECATION")
            (context.getSystemService(Context.WINDOW_SERVICE) as? WindowManager)
                ?.defaultDisplay?.rotation ?: Surface.ROTATION_0
        }
        return when (rotation) {
            Surface.ROTATION_90 -> 90
            Surface.ROTATION_180 -> 180
            Surface.ROTATION_270 -> 270
            else -> 0
        }
    }

    private fun startSystemAudioCapture(mediaProjection: MediaProjection) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            Log.w(TAG, "RECORD_AUDIO not granted — skipping mirror audio capture")
            return
        }
        stopSystemAudioCapture()

        try {
            val captureConfig = AudioPlaybackCaptureConfiguration.Builder(mediaProjection)
                .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                .addMatchingUsage(AudioAttributes.USAGE_GAME)
                .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                .build()

            val audioFormat = AudioFormat.Builder()
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(AUDIO_SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_IN_STEREO)
                .build()

            val minBuf = AudioRecord.getMinBufferSize(
                AUDIO_SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_STEREO,
                AudioFormat.ENCODING_PCM_16BIT,
            ).coerceAtLeast(AUDIO_CHUNK_BYTES * 2)

            val record = AudioRecord.Builder()
                .setAudioFormat(audioFormat)
                .setBufferSizeInBytes(minBuf)
                .setAudioPlaybackCaptureConfig(captureConfig)
                .build()

            if (record.state != AudioRecord.STATE_INITIALIZED) {
                record.release()
                return
            }

            mirrorAudioRecord = record
            sink.sendPacket(
                Packet.build(
                    Packet.TYPE to Packet.AUDIO_CONFIG,
                    "sampleRate" to AUDIO_SAMPLE_RATE,
                    "channels" to AUDIO_CHANNELS,
                ),
            )
            record.startRecording()

            mirrorAudioJob = audioScope.launch {
                val pcm = ByteArray(AUDIO_CHUNK_BYTES)
                while (isActive && running) {
                    val read = record.read(pcm, 0, pcm.size)
                    if (read > 0 && !pausedLowPower) {
                        val tagged = ByteArray(AUDIO_MAGIC.size + read)
                        System.arraycopy(AUDIO_MAGIC, 0, tagged, 0, AUDIO_MAGIC.size)
                        System.arraycopy(pcm, 0, tagged, AUDIO_MAGIC.size, read)
                        sink.sendBinary(tagged)
                    }
                }
            }
            Log.i(TAG, "mirror system audio capture started (44100Hz stereo)")
        } catch (t: Throwable) {
            Log.w(TAG, "mirror audio capture failed: ${t.message}")
            stopSystemAudioCapture()
        }
    }

    private fun stopSystemAudioCapture() {
        mirrorAudioJob?.cancel()
        mirrorAudioJob = null
        try {
            mirrorAudioRecord?.stop()
            mirrorAudioRecord?.release()
        } catch (_: Throwable) {
        }
        mirrorAudioRecord = null
    }

    fun stop() {
        stopSystemAudioCapture()
        if (componentCallbacksRegistered) {
            try {
                context.applicationContext.unregisterComponentCallbacks(componentCallbacks)
            } catch (_: Throwable) {
            }
            componentCallbacksRegistered = false
        }
        if (!running && codec == null) return
        running = false
        pausedLowPower = false
        try {
            virtualDisplay?.release()
        } catch (t: Throwable) {
            Log.w(TAG, "display release: ${t.message}")
        }
        virtualDisplay = null
        try {
            codec?.stop()
            codec?.release()
        } catch (t: Throwable) {
            Log.w(TAG, "codec release: ${t.message}")
        }
        codec = null
        try {
            projection?.stop()
        } catch (t: Throwable) {
            Log.w(TAG, "projection stop: ${t.message}")
        }
        projection = null
        encodeThread?.quitSafely()
        encodeThread = null
        encodeHandler = null
        lastRotationDegrees = -1
        Log.i(TAG, "stopped")
    }

    fun handlePacket(json: JsonObject) {
        when (Packet.type(json)) {
            Packet.MIRROR_START -> handleMirrorStart()

            Packet.MIRROR_CONTROL -> {
                when (Packet.string(json, "action")) {
                    "stop" -> {
                        stop()
                        onStopped()
                    }
                    "start" -> handleMirrorStart()
                }
            }

            Packet.DEX_HINT -> {
                try {
                    context.startActivity(
                        Intent("com.samsung.android.app.dex.action.START_DEX_MODE")
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                    )
                } catch (_: Throwable) {
                }
            }

            Packet.DEX_TOGGLE -> toggleSamsungDex()

            Packet.DRAG_FILE_REQUEST -> {
                val x = Packet.double(json, "x").toFloat()
                val y = Packet.double(json, "y").toFloat()
                handleDragFileRequest(x, y)
            }

            Packet.DRAG_FILE_BOX -> {
                val x1 = Packet.double(json, "x1").toFloat()
                val y1 = Packet.double(json, "y1").toFloat()
                val x2 = Packet.double(json, "x2").toFloat()
                val y2 = Packet.double(json, "y2").toFloat()
                val dex = json.get("dex")?.takeIf { !it.isJsonNull }?.asBoolean ?: false
                handleDragFileBox(x1, y1, x2, y2, dex)
            }

            Packet.INPUT -> {
                when (Packet.string(json, "action")) {
                    "tap" -> {
                        val x = Packet.double(json, "x").toFloat()
                        val y = Packet.double(json, "y").toFloat()
                        BridgeAccessibilityService.tap(x, y)
                    }
                    "swipe" -> {
                        val x1 = Packet.double(json, "x1").toFloat()
                        val y1 = Packet.double(json, "y1").toFloat()
                        val x2 = Packet.double(json, "x2").toFloat()
                        val y2 = Packet.double(json, "y2").toFloat()
                        BridgeAccessibilityService.swipe(x1, y1, x2, y2)
                    }
                    "key" -> {
                        val keyCode = Packet.int(json, "keyCode")
                        val chars = Packet.string(json, "text")
                        BridgeAccessibilityService.sendKey(keyCode, chars)
                    }
                }
            }
        }
    }

    private fun toggleSamsungDex() {
        try {
            context.startActivity(
                Intent("com.samsung.android.app.dex.action.TOGGLE_DEX_MODE")
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            return
        } catch (_: Throwable) {
        }
        try {
            context.startActivity(
                Intent("com.samsung.android.desktopmode.action.TOGGLE")
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            return
        } catch (_: Throwable) {
        }
        sink.sendPacket(Packet.build(Packet.TYPE to Packet.DEX_UNAVAILABLE))
    }

    private fun handleDragFileRequest(x: Float, y: Float) {
        val label = BridgeAccessibilityService.findFileLabelAt(x, y) ?: return
        val file = locateMatchingEntries(listOf(label)).firstOrNull() ?: return
        Log.i(TAG, "drag_file_request matched ${file.absolutePath}")
        onSendDraggedFile(file)
    }

    private fun handleDragFileBox(x1: Float, y1: Float, x2: Float, y2: Float, dexMode: Boolean) {
        val labels = BridgeAccessibilityService.findLabelsInBox(x1, y1, x2, y2, dexMode)
        val matched = locateMatchingEntries(labels)
        val out = JsonObject()
        out.addProperty(Packet.TYPE, Packet.DRAG_FILES_RESOLVED)
        val labelArr = com.google.gson.JsonArray()
        for (l in labels) {
            labelArr.add(l)
        }
        out.add("labels", labelArr)
        val arr = com.google.gson.JsonArray()
        for (entry in matched) {
            val item = JsonObject()
            item.addProperty("name", entry.name)
            item.addProperty("path", entry.absolutePath)
            item.addProperty("isDirectory", entry.isDirectory)
            item.addProperty("size", if (entry.isFile) entry.length() else 0L)
            arr.add(item)
        }
        out.add("items", arr)
        sink.sendPacket(out.toString())
        Log.i(TAG, "drag_file_box labels=${labels.size} matched=${matched.size}")
    }

    private fun locateMatchingEntries(labels: List<String>): List<File> {
        if (labels.isEmpty()) return emptyList()
        val cleaned = labels.flatMap { raw ->
            raw.split('\n', ',').map { it.substringAfterLast('/').trim() }
        }.filter { it.length >= 2 && !it.startsWith(".") }.distinct()
        if (cleaned.isEmpty()) return emptyList()

        val roots = listOfNotNull(
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
            File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DCIM), "Camera"),
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DCIM),
            File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES), "Screenshots"),
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES),
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS),
            Environment.getExternalStorageDirectory(),
        ).filter { it.exists() && it.isDirectory }.distinctBy { it.absolutePath }

        // Collect candidate files & folders up to depth 2 under common roots.
        val pool = mutableListOf<File>()
        val seenPool = HashSet<String>()
        fun addChildren(dir: File, depth: Int) {
            val children = dir.listFiles() ?: return
            for (child in children) {
                if (child.name.startsWith(".")) continue
                if (seenPool.add(child.absolutePath)) {
                    pool.add(child)
                }
                if (depth > 0 && child.isDirectory && child.name != "Android") {
                    addChildren(child, depth - 1)
                }
            }
        }
        for (root in roots) {
            val isSdRoot = root.absolutePath == Environment.getExternalStorageDirectory().absolutePath
            addChildren(root, if (isSdRoot) 1 else 2)
        }

        val matched = LinkedHashMap<String, File>()
        for (label in cleaned) {
            val ellipsized = label.endsWith("…") || label.endsWith("...")
            val prefix = if (ellipsized) label.trimEnd('…', '.').trim() else ""
            val hit = pool.firstOrNull { f ->
                f.name.equals(label, ignoreCase = true) ||
                    (f.isFile && f.nameWithoutExtension.equals(label, ignoreCase = true)) ||
                    (ellipsized && prefix.length >= 4 && f.name.startsWith(prefix, ignoreCase = true))
            }
            if (hit != null) {
                matched[hit.absolutePath] = hit
            }
        }
        return matched.values.toList()
    }

    private fun targetSize(): Pair<Int, Int> {
        val metrics = context.resources.displayMetrics
        val width = metrics.widthPixels
        val height = metrics.heightPixels

        val scale = minOf(
            MAX_LONG_EDGE.toFloat() / maxOf(width, height),
            MAX_SHORT_EDGE.toFloat() / minOf(width, height),
            1f,
        )

        val scaledWidth = (width * scale).toInt() and 1.inv()
        val scaledHeight = (height * scale).toInt() and 1.inv()
        return Pair(maxOf(scaledWidth, 2), maxOf(scaledHeight, 2))
    }

    private val codecCallback = object : MediaCodec.Callback() {
        override fun onInputBufferAvailable(codec: MediaCodec, index: Int) = Unit

        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {
            val raw0 = format.getByteBuffer("csd-0")?.let { bytesOf(it) } ?: ByteArray(0)
            val raw1 = format.getByteBuffer("csd-1")?.let { bytesOf(it) } ?: ByteArray(0)
            sendFormatIfReady(
                width = format.getInteger(MediaFormat.KEY_WIDTH),
                height = format.getInteger(MediaFormat.KEY_HEIGHT),
                raw0 = raw0,
                raw1 = raw1,
            )
        }

        override fun onOutputBufferAvailable(
            codec: MediaCodec,
            index: Int,
            info: MediaCodec.BufferInfo,
        ) {
            if (!running || Thread.currentThread().isInterrupted || pausedLowPower) {
                try {
                    codec.releaseOutputBuffer(index, false)
                } catch (_: Throwable) {
                }
                return
            }

            // Cap frame rate so the encoder thread does not burn CPU between frames.
            // Drop instead of sleep: sleeping stalls the codec's callback thread and delays
            // buffer release, causing dropped frames and added latency.
            val elapsed = System.currentTimeMillis() - lastFrameSentAt
            if (elapsed in 0 until FRAME_INTERVAL_MS && (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                try {
                    codec.releaseOutputBuffer(index, false)
                } catch (_: Throwable) {
                }
                return
            }

            val output = try {
                codec.getOutputBuffer(index)
            } catch (t: Throwable) {
                null
            } ?: run {
                codec.releaseOutputBuffer(index, false)
                return
            }
            try {
                if (info.size > 0) {
                    output.position(info.offset)
                    output.limit(info.offset + info.size)
                    if ((info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                        val configBytes = ByteArray(info.size)
                        output.duplicate().get(configBytes)
                        val (width, height) = targetSize()
                        sendFormatIfReady(width, height, configBytes, ByteArray(0))
                    }
                    sendFrame(output, info.size)
                    lastFrameSentAt = System.currentTimeMillis()
                }
            } catch (t: Throwable) {
                Log.w(TAG, "frame send failed: ${t.message}")
            } finally {
                try {
                    codec.releaseOutputBuffer(index, false)
                } catch (_: Throwable) {
                }
            }
        }

        override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
            Log.w(TAG, "codec error: ${e.diagnosticInfo}")
            stop()
            onStopped()
        }
    }

    private fun sendFormatIfReady(width: Int, height: Int, raw0: ByteArray, raw1: ByteArray) {
        val nalus = splitAnnexBNalus(raw0) + splitAnnexBNalus(raw1)
        var sps: ByteArray? = null
        var pps: ByteArray? = null
        for (nal in nalus) {
            if (nal.isEmpty()) continue
            when (nal[0].toInt() and 0x1F) {
                7 -> if (sps == null) sps = nal
                8 -> if (pps == null) pps = nal
            }
        }
        val finalSps = sps ?: raw0.takeIf { it.isNotEmpty() } ?: return
        val finalPps = pps ?: raw1.takeIf { it.isNotEmpty() } ?: return
        sink.sendPacket(
            Packet.build(
                Packet.TYPE to Packet.VIDEO_FORMAT,
                "codec" to MIME,
                "width" to width,
                "height" to height,
                "csd0" to android.util.Base64.encodeToString(finalSps, android.util.Base64.NO_WRAP),
                "csd1" to android.util.Base64.encodeToString(finalPps, android.util.Base64.NO_WRAP),
            ),
        )
        Log.i(TAG, "sent video_format ${width}x$height (sps=${finalSps.size}, pps=${finalPps.size})")
    }

    private fun splitAnnexBNalus(data: ByteArray): List<ByteArray> {
        if (data.isEmpty()) return emptyList()
        val nalus = mutableListOf<ByteArray>()
        var i = 0
        var start = -1
        while (i < data.size) {
            val scLen = when {
                i + 3 < data.size && data[i] == 0.toByte() && data[i + 1] == 0.toByte() &&
                    data[i + 2] == 0.toByte() && data[i + 3] == 1.toByte() -> 4
                i + 2 < data.size && data[i] == 0.toByte() && data[i + 1] == 0.toByte() &&
                    data[i + 2] == 1.toByte() -> 3
                else -> 0
            }
            if (scLen > 0) {
                if (start >= 0 && i > start) {
                    nalus.add(data.copyOfRange(start, i))
                }
                i += scLen
                start = i
            } else {
                i++
            }
        }
        if (start >= 0 && start < data.size) {
            nalus.add(data.copyOfRange(start, data.size))
        } else if (start < 0) {
            nalus.add(data)
        }
        return nalus
    }

    private fun bytesOf(buffer: ByteBuffer): ByteArray {
        val bytes = ByteArray(buffer.remaining())
        buffer.duplicate().get(bytes)
        return bytes
    }

    private fun sendFrame(source: ByteBuffer, size: Int) {
        val payload = ByteArray(size)
        source.get(payload)
        val frame = ByteArray(LENGTH_HEADER_BYTES + payload.size)
        frame[0] = ((payload.size ushr 24) and 0xFF).toByte()
        frame[1] = ((payload.size ushr 16) and 0xFF).toByte()
        frame[2] = ((payload.size ushr 8) and 0xFF).toByte()
        frame[3] = (payload.size and 0xFF).toByte()
        System.arraycopy(payload, 0, frame, LENGTH_HEADER_BYTES, payload.size)
        sink.sendBinary(frame)
    }

    fun isFeature(): Feature = Feature.SCREEN_MIRROR
}
