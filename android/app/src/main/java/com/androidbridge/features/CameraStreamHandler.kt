package com.androidbridge.features

import android.Manifest
import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.ComponentCallbacks2
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.drawable.GradientDrawable
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.display.DisplayManager
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaRecorder
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.telephony.PhoneStateListener
import android.telephony.TelephonyManager
import android.util.Base64
import android.util.Log
import android.view.Gravity
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.TextView
import com.androidbridge.shared.BridgePrefs
import com.androidbridge.shared.Feature
import com.androidbridge.shared.Packet
import com.google.gson.JsonArray
import com.google.gson.JsonObject
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.atan

/**
 * Phone as Webcam — Android side.
 *
 * Streams Camera2 H.264 baseline video (prefix byte 0x02 + [len:4 BE] + payload)
 * and 44.1 kHz stereo 16-bit PCM mic audio (prefix "WCA0" + 4096-byte chunks) over WebSocket.
 * Handles live camera switching, quality presets, torch, digital zoom, floating preview
 * overlay, WakeLock + low-battery protection, call pause/resume, camera-taken retry,
 * rotation updates, and queue-depth backpressure.
 */
class CameraStreamHandler(
    private val context: Context,
    private val sink: Packet.Sink,
    private val enabled: () -> Boolean,
    private val onStateChanged: (active: Boolean, resolution: String, fps: Int) -> Unit,
) {
    companion object {
        private const val TAG = "AndroidBridge/webcam"
        private const val MIME = MediaFormat.MIMETYPE_VIDEO_AVC
        private const val PREFIX_WEBCAM_VIDEO: Byte = 0x02
        private val WEBCAM_AUDIO_MAGIC = byteArrayOf(0x57, 0x43, 0x41, 0x30) // "WCA0"
        private const val AUDIO_SAMPLE_RATE = 44_100
        private const val AUDIO_CHANNELS = 2
        private const val AUDIO_CHUNK_BYTES = 4096
        private const val MAX_QUEUE_DEPTH = 10
        private const val MAX_DISCONNECT_RETRIES = 5
        private const val RETRY_DELAY_MS = 3_000L
    }

    data class CameraInfo(val id: String, val label: String, val facing: String)

    data class QualityPreset(val mode: String, val width: Int, val height: Int, val fps: Int, val bitRate: Int)

    private val presets = mapOf(
        "performance" to QualityPreset("performance", 640, 480, 15, 1_000_000),
        "hd" to QualityPreset("hd", 1280, 720, 30, 2_500_000),
        "fhd" to QualityPreset("fhd", 1920, 1080, 30, 4_000_000),
    )

    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val cameraManager = appContext.getSystemService(Context.CAMERA_SERVICE) as CameraManager
    private val windowManager = appContext.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val powerManager = appContext.getSystemService(Context.POWER_SERVICE) as PowerManager
    private val telephony = appContext.getSystemService(Context.TELEPHONY_SERVICE) as TelephonyManager

    private var cameraThread: HandlerThread? = null
    private var cameraHandler: Handler? = null
    private var cameraDevice: CameraDevice? = null
    private var captureSession: CameraCaptureSession? = null
    private var previewRequestBuilder: CaptureRequest.Builder? = null
    private var codec: MediaCodec? = null
    private var codecInputSurface: Surface? = null

    private val audioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var audioRecord: AudioRecord? = null
    private var audioJob: Job? = null

    private var wakeLock: PowerManager.WakeLock? = null
    private var overlayRoot: FrameLayout? = null
    private var overlaySurface: Surface? = null

    private var availableCameras: List<CameraInfo> = emptyList()
    private var currentCameraId: String = ""
    private var activePreset: QualityPreset = presets["hd"] ?: QualityPreset("hd", 1280, 720, 30, 2_500_000)

    @Volatile
    private var running = false

    @Volatile
    private var pausedForCall = false

    @Volatile
    private var micEnabled = true

    @Volatile
    private var torchEnabled = false

    @Volatile
    private var zoomLevel = 1.0f

    @Volatile
    private var queueDepth = 0
    private val atomicQueue = AtomicInteger(0)

    private var disconnectRetryCount = 0
    private var lastRotationDegrees = -1
    private var componentCallbacksRegistered = false
    private var batteryReceiverRegistered = false

    @Suppress("DEPRECATION")
    private var callListener: PhoneStateListener? = null

    fun isRunning(): Boolean = running
    fun activeResolution(): String = "${activePreset.width}x${activePreset.height}"
    fun activeFps(): Int = activePreset.fps

    private val componentCallbacks = object : ComponentCallbacks2 {
        override fun onConfigurationChanged(newConfig: Configuration) {
            if (!running) return
            val deg = currentDisplayRotationDegrees()
            if (deg != lastRotationDegrees) {
                lastRotationDegrees = deg
                sink.sendPacket(
                    Packet.build(
                        Packet.TYPE to Packet.WEBCAM_ROTATION,
                        "degrees" to deg,
                    ),
                )
            }
        }

        @Deprecated("Deprecated in Java")
        override fun onLowMemory() = Unit
        override fun onTrimMemory(level: Int) = Unit
    }

    private val batteryReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            if (!running || intent == null) return
            val level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
            val scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100)
            if (level >= 0 && scale > 0) {
                val pct = (level * 100) / scale
                if (pct < 5) {
                    Log.w(TAG, "battery critically low ($pct%) — stopping webcam")
                    releaseWakeLock()
                    sink.sendPacket(
                        Packet.build(
                            Packet.TYPE to Packet.WEBCAM_ERROR,
                            "reason" to "low_battery",
                        ),
                    )
                    // BroadcastReceiver.onReceive runs on the main thread; stop() does
                    // camera/encoder cleanup that must not block it. Dispatch off-main.
                    CoroutineScope(Dispatchers.IO).launch {
                        stop()
                    }
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun createCallListener(): PhoneStateListener = object : PhoneStateListener() {
        override fun onCallStateChanged(state: Int, phoneNumber: String?) {
            if (!running) return
            when (state) {
                TelephonyManager.CALL_STATE_RINGING -> {
                    if (!pausedForCall) {
                        pausedForCall = true
                        sink.sendPacket(
                            Packet.build(
                                Packet.TYPE to Packet.WEBCAM_PAUSED,
                                "reason" to "call",
                            ),
                        )
                    }
                }
                TelephonyManager.CALL_STATE_IDLE -> {
                    if (pausedForCall) {
                        pausedForCall = false
                        sink.sendPacket(Packet.build(Packet.TYPE to Packet.WEBCAM_RESUMED))
                    }
                }
            }
        }
    }

    // ------------------------------------------------------------- lifecycle

    fun start(qualityMode: String? = null) {
        if (running) return
        if (!hasPermission(Manifest.permission.CAMERA)) {
            Log.w(TAG, "CAMERA permission missing")
            sink.sendPacket(Packet.build(Packet.TYPE to Packet.WEBCAM_ERROR, "reason" to "no_camera_permission"))
            return
        }

        val mode = qualityMode ?: BridgePrefs.webcamQuality(appContext)
        activePreset = presets[mode] ?: presets["hd"] ?: QualityPreset("hd", 1280, 720, 30, 2_500_000)
        BridgePrefs.setWebcamQuality(appContext, activePreset.mode)

        availableCameras = discoverCameras()
        sendCameraList()

        val defaultCam = availableCameras.firstOrNull { it.facing == "rear" }
            ?: availableCameras.firstOrNull()
            ?: run {
                sink.sendPacket(Packet.build(Packet.TYPE to Packet.WEBCAM_ERROR, "reason" to "no_cameras"))
                return
            }
        currentCameraId = defaultCam.id
        disconnectRetryCount = 0
        pausedForCall = false
        torchEnabled = false
        zoomLevel = 1.0f

        val thread = HandlerThread("bridge-webcam").apply { start() }
        cameraThread = thread
        cameraHandler = Handler(thread.looper)

        acquireWakeLock()
        registerSystemObservers()

        running = true
        setupEncoder()
        mainHandler.post { showPreviewOverlay() }
        openCamera(currentCameraId)
        if (micEnabled) startMicCapture()

        lastRotationDegrees = currentDisplayRotationDegrees()
        onStateChanged(true, activeResolution(), activeFps())
        Log.i(TAG, "webcam started: cam=$currentCameraId ${activeResolution()} @ ${activeFps()}fps")
    }

    fun stop() {
        val wasRunning = running || codec != null || cameraDevice != null
        running = false
        pausedForCall = false

        stopMicCapture()
        closeCameraOnly()
        releaseEncoder()
        unregisterSystemObservers()
        releaseWakeLock()
        mainHandler.post { removePreviewOverlay() }

        cameraThread?.quitSafely()
        cameraThread = null
        cameraHandler = null

        if (wasRunning) {
            sink.sendPacket(Packet.build(Packet.TYPE to Packet.WEBCAM_STOPPED))
            onStateChanged(false, "", 0)
            Log.i(TAG, "webcam stopped")
        }
    }

    // ------------------------------------------------------------- discovery

    private fun discoverCameras(): List<CameraInfo> {
        val list = mutableListOf<CameraInfo>()
        var addedRearMain = false
        var addedUltra = false
        var addedTele = false
        var addedFront = false

        try {
            for (id in cameraManager.cameraIdList) {
                val chars = cameraManager.getCameraCharacteristics(id)
                val facing = chars.get(CameraCharacteristics.LENS_FACING) ?: continue
                val maxZoom = chars.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) ?: 1.0f
                val fov = computeHorizontalFovDegrees(chars)

                when (facing) {
                    CameraCharacteristics.LENS_FACING_FRONT -> {
                        if (!addedFront) {
                            list.add(CameraInfo(id, "Front", "front"))
                            addedFront = true
                        }
                    }
                    CameraCharacteristics.LENS_FACING_BACK -> {
                        if (maxZoom <= 1.1f && fov > 90.0 && !addedUltra) {
                            list.add(CameraInfo(id, "Ultrawide", "rear_ultra"))
                            addedUltra = true
                        } else if (maxZoom > 2.0f && addedRearMain && !addedTele) {
                            list.add(CameraInfo(id, "Telephoto", "rear_tele"))
                            addedTele = true
                        } else if (!addedRearMain) {
                            list.add(CameraInfo(id, "Rear Main", "rear"))
                            addedRearMain = true
                        }
                    }
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "discoverCameras failed: ${t.message}")
        }
        return list
    }

    private fun computeHorizontalFovDegrees(chars: CameraCharacteristics): Double {
        return try {
            val focalLengths = chars.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS) ?: return 60.0
            val sensorSize = chars.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE) ?: return 60.0
            if (focalLengths.isEmpty() || focalLengths[0] <= 0f) return 60.0
            val rad = 2.0 * atan((sensorSize.width / (2.0 * focalLengths[0])).toDouble())
            Math.toDegrees(rad)
        } catch (_: Throwable) {
            60.0
        }
    }

    private fun sendCameraList() {
        val obj = JsonObject()
        obj.addProperty(Packet.TYPE, Packet.WEBCAM_CAMERAS)
        val arr = JsonArray()
        for (cam in availableCameras) {
            val item = JsonObject()
            item.addProperty("id", cam.id)
            item.addProperty("label", cam.label)
            item.addProperty("facing", cam.facing)
            arr.add(item)
        }
        obj.add("cameras", arr)
        sink.sendPacket(obj.toString())
    }

    // ------------------------------------------------------------- controls

    fun handlePacket(json: JsonObject) {
        when (Packet.type(json)) {
            Packet.WEBCAM_START -> start()
            Packet.WEBCAM_STOP -> stop()
            Packet.WEBCAM_SELECT -> {
                val id = Packet.string(json, "cameraId")
                if (id.isNotEmpty() && running) switchCamera(id)
            }
            Packet.WEBCAM_QUALITY -> {
                val mode = Packet.string(json, "mode")
                if (presets.containsKey(mode)) {
                    BridgePrefs.setWebcamQuality(appContext, mode)
                    if (running) {
                        val camId = currentCameraId
                        stop()
                        start(mode)
                        if (camId.isNotEmpty() && camId != currentCameraId) {
                            switchCamera(camId)
                        }
                    }
                }
            }
            Packet.WEBCAM_MIC -> {
                val enable = json.get("enabled")?.asBoolean ?: true
                micEnabled = enable
                if (running) {
                    if (enable) startMicCapture() else stopMicCapture()
                }
            }
            Packet.WEBCAM_TORCH -> {
                val enable = json.get("enabled")?.asBoolean ?: false
                setTorch(enable)
            }
            Packet.WEBCAM_ZOOM -> {
                val level = Packet.double(json, "level").toFloat().coerceAtLeast(1.0f)
                applyZoom(level)
            }
        }
    }

    /** Closes current CameraDevice and opens the new one while keeping MediaCodec running. */
    fun switchCamera(cameraId: String) {
        if (!running || cameraId == currentCameraId) return
        currentCameraId = cameraId
        torchEnabled = false
        zoomLevel = 1.0f
        cameraHandler?.post {
            closeCameraOnly()
            openCamera(cameraId)
        }
    }

    private fun setTorch(enabled: Boolean) {
        if (!running || currentCameraId.isEmpty()) return
        val cam = availableCameras.firstOrNull { it.id == currentCameraId }
        if (cam?.facing == "front") return
        torchEnabled = enabled
        try {
            previewRequestBuilder?.set(
                CaptureRequest.FLASH_MODE,
                if (enabled) CaptureRequest.FLASH_MODE_TORCH else CaptureRequest.FLASH_MODE_OFF,
            )
            val req = previewRequestBuilder?.build()
            if (req != null) {
                captureSession?.setRepeatingRequest(req, null, cameraHandler)
            } else {
                cameraManager.setTorchMode(currentCameraId, enabled)
            }
        } catch (t: Throwable) {
            try {
                cameraManager.setTorchMode(currentCameraId, enabled)
            } catch (_: Throwable) {
                Log.w(TAG, "torch failed: ${t.message}")
            }
        }
    }

    private fun applyZoom(level: Float) {
        if (!running || currentCameraId.isEmpty()) return
        try {
            val chars = cameraManager.getCameraCharacteristics(currentCameraId)
            val maxZoom = chars.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) ?: 1.0f
            val sensorRect = chars.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE) ?: return
            val clamped = level.coerceIn(1.0f, maxZoom)
            zoomLevel = clamped

            val cropW = (sensorRect.width() / clamped).toInt()
            val cropH = (sensorRect.height() / clamped).toInt()
            val left = (sensorRect.width() - cropW) / 2
            val top = (sensorRect.height() - cropH) / 2
            val zoomedRect = Rect(left, top, left + cropW, top + cropH)

            previewRequestBuilder?.set(CaptureRequest.SCALER_CROP_REGION, zoomedRect)
            previewRequestBuilder?.build()?.let { req ->
                captureSession?.setRepeatingRequest(req, null, cameraHandler)
            }
        } catch (t: Throwable) {
            Log.w(TAG, "zoom failed: ${t.message}")
        }
    }

    // ------------------------------------------------------------- Camera2 + MediaCodec

    private fun setupEncoder() {
        val p = activePreset
        val format = MediaFormat.createVideoFormat(MIME, p.width, p.height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, p.bitRate)
            setInteger(MediaFormat.KEY_FRAME_RATE, p.fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileBaseline)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                setInteger(MediaFormat.KEY_LEVEL, MediaCodecInfo.CodecProfileLevel.AVCLevel41)
            }
        }

        val encoder = MediaCodec.createEncoderByType(MIME)
        encoder.setCallback(codecCallback, cameraHandler)
        encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        codecInputSurface = encoder.createInputSurface()
        encoder.start()
        codec = encoder
    }

    private fun releaseEncoder() {
        try {
            codec?.stop()
            codec?.release()
        } catch (_: Throwable) {
        }
        codec = null
        try {
            codecInputSurface?.release()
        } catch (_: Throwable) {
        }
        codecInputSurface = null
    }

    @SuppressLint("MissingPermission")
    private fun openCamera(cameraId: String) {
        if (!running || !hasPermission(Manifest.permission.CAMERA)) return
        try {
            cameraManager.openCamera(
                cameraId,
                object : CameraDevice.StateCallback() {
                    override fun onOpened(camera: CameraDevice) {
                        if (!running) {
                            camera.close()
                            return
                        }
                        disconnectRetryCount = 0
                        cameraDevice = camera
                        createCaptureSession(camera)
                    }

                    override fun onDisconnected(camera: CameraDevice) {
                        camera.close()
                        if (cameraDevice === camera) cameraDevice = null
                        if (!running) return
                        sink.sendPacket(
                            Packet.build(
                                Packet.TYPE to Packet.WEBCAM_ERROR,
                                "reason" to "camera_taken",
                            ),
                        )
                        if (disconnectRetryCount < MAX_DISCONNECT_RETRIES) {
                            disconnectRetryCount++
                            cameraHandler?.postDelayed({
                                if (running) openCamera(currentCameraId)
                            }, RETRY_DELAY_MS)
                        } else {
                            stop()
                        }
                    }

                    override fun onError(camera: CameraDevice, error: Int) {
                        camera.close()
                        if (cameraDevice === camera) cameraDevice = null
                        Log.w(TAG, "camera error $error")
                    }
                },
                cameraHandler,
            )
        } catch (t: Throwable) {
            Log.w(TAG, "openCamera failed: ${t.message}")
        }
    }

    @Suppress("DEPRECATION")
    private fun createCaptureSession(camera: CameraDevice) {
        val surfaces = mutableListOf<Surface>()
        val encSurface = codecInputSurface ?: return
        surfaces.add(encSurface)
        overlaySurface?.takeIf { it.isValid }?.let { surfaces.add(it) }

        try {
            val builder = camera.createCaptureRequest(CameraDevice.TEMPLATE_RECORD).apply {
                surfaces.forEach { addTarget(it) }
                set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO)
                set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON)
                if (torchEnabled) {
                    set(CaptureRequest.FLASH_MODE, CaptureRequest.FLASH_MODE_TORCH)
                }
            }
            previewRequestBuilder = builder

            camera.createCaptureSession(
                surfaces,
                object : CameraCaptureSession.StateCallback() {
                    override fun onConfigured(session: CameraCaptureSession) {
                        if (!running) {
                            session.close()
                            return
                        }
                        captureSession = session
                        try {
                            session.setRepeatingRequest(builder.build(), null, cameraHandler)
                        } catch (t: Throwable) {
                            Log.w(TAG, "setRepeatingRequest failed: ${t.message}")
                        }
                    }

                    override fun onConfigureFailed(session: CameraCaptureSession) {
                        Log.w(TAG, "capture session configure failed")
                    }
                },
                cameraHandler,
            )
        } catch (t: Throwable) {
            Log.w(TAG, "createCaptureSession failed: ${t.message}")
        }
    }

    private fun closeCameraOnly() {
        try {
            captureSession?.close()
        } catch (_: Throwable) {
        }
        captureSession = null
        try {
            cameraDevice?.close()
        } catch (_: Throwable) {
        }
        cameraDevice = null
        previewRequestBuilder = null
    }

    private val codecCallback = object : MediaCodec.Callback() {
        override fun onInputBufferAvailable(codec: MediaCodec, index: Int) = Unit

        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {
            val raw0 = format.getByteBuffer("csd-0")?.let { bytesOf(it) } ?: ByteArray(0)
            val raw1 = format.getByteBuffer("csd-1")?.let { bytesOf(it) } ?: ByteArray(0)
            sendWebcamFormat(raw0, raw1)
        }

        override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            val output = try {
                codec.getOutputBuffer(index)
            } catch (_: Throwable) {
                null
            } ?: run {
                try { codec.releaseOutputBuffer(index, false) } catch (_: Throwable) {}
                return
            }
            try {
                if (info.size > 0 && running && !pausedForCall) {
                    output.position(info.offset)
                    output.limit(info.offset + info.size)
                    if ((info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                        val cfg = ByteArray(info.size)
                        output.duplicate().get(cfg)
                        sendWebcamFormat(cfg, ByteArray(0))
                    }
                    sendWebcamFrame(output, info.size)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "webcam frame send failed: ${t.message}")
            } finally {
                try { codec.releaseOutputBuffer(index, false) } catch (_: Throwable) {}
            }
        }

        override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
            Log.w(TAG, "webcam codec error: ${e.diagnosticInfo}")
        }
    }

    private fun sendWebcamFormat(raw0: ByteArray, raw1: ByteArray) {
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
                Packet.TYPE to Packet.WEBCAM_FORMAT,
                "sps" to Base64.encodeToString(finalSps, Base64.NO_WRAP),
                "pps" to Base64.encodeToString(finalPps, Base64.NO_WRAP),
                "width" to activePreset.width,
                "height" to activePreset.height,
                "fps" to activePreset.fps,
            ),
        )
    }

    /** Sends [0x02][len:4 BE][H.264 access unit], dropping frame if queue depth > 10. */
    private fun sendWebcamFrame(source: ByteBuffer, size: Int) {
        val currentDepth = atomicQueue.incrementAndGet()
        queueDepth = currentDepth
        if (currentDepth > MAX_QUEUE_DEPTH) {
            atomicQueue.decrementAndGet()
            queueDepth = atomicQueue.get()
            return
        }
        try {
            val payload = ByteArray(size)
            source.get(payload)
            val frame = ByteArray(1 + 4 + payload.size)
            frame[0] = PREFIX_WEBCAM_VIDEO
            frame[1] = ((payload.size ushr 24) and 0xFF).toByte()
            frame[2] = ((payload.size ushr 16) and 0xFF).toByte()
            frame[3] = ((payload.size ushr 8) and 0xFF).toByte()
            frame[4] = (payload.size and 0xFF).toByte()
            System.arraycopy(payload, 0, frame, 5, payload.size)
            sink.sendBinary(frame)
        } finally {
            queueDepth = atomicQueue.decrementAndGet()
        }
    }

    // ------------------------------------------------------------- mic audio

    @SuppressLint("MissingPermission")
    private fun startMicCapture() {
        if (audioJob != null || !hasPermission(Manifest.permission.RECORD_AUDIO)) return
        val minBuf = AudioRecord.getMinBufferSize(
            AUDIO_SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_STEREO,
            AudioFormat.ENCODING_PCM_16BIT,
        ).coerceAtLeast(AUDIO_CHUNK_BYTES * 2)

        val record = try {
            AudioRecord(
                MediaRecorder.AudioSource.MIC,
                AUDIO_SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_STEREO,
                AudioFormat.ENCODING_PCM_16BIT,
                minBuf,
            )
        } catch (t: Throwable) {
            Log.w(TAG, "webcam AudioRecord failed: ${t.message}")
            return
        }

        if (record.state != AudioRecord.STATE_INITIALIZED) {
            record.release()
            return
        }

        audioRecord = record
        sink.sendPacket(
            Packet.build(
                Packet.TYPE to Packet.WEBCAM_AUDIO_CONFIG,
                "sampleRate" to AUDIO_SAMPLE_RATE,
                "channels" to AUDIO_CHANNELS,
            ),
        )
        record.startRecording()

        audioJob = audioScope.launch {
            val pcm = ByteArray(AUDIO_CHUNK_BYTES)
            while (isActive && running && micEnabled) {
                val read = record.read(pcm, 0, pcm.size)
                if (read > 0 && !pausedForCall) {
                    val tagged = ByteArray(WEBCAM_AUDIO_MAGIC.size + read)
                    System.arraycopy(WEBCAM_AUDIO_MAGIC, 0, tagged, 0, WEBCAM_AUDIO_MAGIC.size)
                    System.arraycopy(pcm, 0, tagged, WEBCAM_AUDIO_MAGIC.size, read)
                    sink.sendBinary(tagged)
                }
            }
        }
    }

    private fun stopMicCapture() {
        audioJob?.cancel()
        audioJob = null
        try {
            audioRecord?.stop()
            audioRecord?.release()
        } catch (_: Throwable) {
        }
        audioRecord = null
    }

    // ------------------------------------------------------------- floating overlay

    private fun showPreviewOverlay() {
        if (overlayRoot != null) return
        if (!Settings.canDrawOverlays(appContext)) return
        val density = appContext.resources.displayMetrics.density
        val widthPx = (160 * density).toInt()
        val heightPx = (120 * density).toInt()
        val marginPx = (14 * density).toInt()

        val container = FrameLayout(appContext).apply {
            background = GradientDrawable().apply {
                setColor(Color.BLACK)
                cornerRadius = 14f * density
            }
            clipToOutline = true
            elevation = 8f * density
        }

        val surfaceView = SurfaceView(appContext)
        surfaceView.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) {
                overlaySurface = holder.surface
                cameraDevice?.let { cam ->
                    cameraHandler?.post { createCaptureSession(cam) }
                }
            }

            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = Unit

            override fun surfaceDestroyed(holder: SurfaceHolder) {
                overlaySurface = null
            }
        })
        container.addView(
            surfaceView,
            FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT),
        )

        val closeBtn = TextView(appContext).apply {
            text = "✕"
            textSize = 14f
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
            background = GradientDrawable().apply {
                setColor(0xAA000000.toInt())
                shape = GradientDrawable.OVAL
            }
            setOnClickListener { stop() }
        }
        val btnSize = (28 * density).toInt()
        container.addView(
            closeBtn,
            FrameLayout.LayoutParams(btnSize, btnSize, Gravity.TOP or Gravity.END).apply {
                topMargin = (6 * density).toInt()
                marginEnd = (6 * density).toInt()
            },
        )

        val params = WindowManager.LayoutParams(
            widthPx,
            heightPx,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.END
            x = marginPx
            y = marginPx * 3
        }

        try {
            windowManager.addView(container, params)
            overlayRoot = container
        } catch (t: Throwable) {
            Log.w(TAG, "overlay addView failed: ${t.message}")
        }
    }

    private fun removePreviewOverlay() {
        overlaySurface = null
        overlayRoot?.let {
            try {
                windowManager.removeView(it)
            } catch (_: Throwable) {
            }
        }
        overlayRoot = null
    }

    // ------------------------------------------------------------- wake lock & observers

    @SuppressLint("WakelockTimeout")
    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        try {
            wakeLock = powerManager.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "AndroidBridge::WebcamActive",
            ).apply { acquire() }
        } catch (_: Throwable) {
        }
    }

    private fun releaseWakeLock() {
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (_: Throwable) {
        }
        wakeLock = null
    }

    @Suppress("DEPRECATION")
    private fun registerSystemObservers() {
        if (!componentCallbacksRegistered) {
            appContext.registerComponentCallbacks(componentCallbacks)
            componentCallbacksRegistered = true
        }
        if (!batteryReceiverRegistered) {
            val filter = IntentFilter(Intent.ACTION_BATTERY_CHANGED)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                appContext.registerReceiver(batteryReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                appContext.registerReceiver(batteryReceiver, filter)
            }
            batteryReceiverRegistered = true
        }
        if (callListener == null && hasPermission(Manifest.permission.READ_PHONE_STATE)) {
            mainHandler.post {
                try {
                    val listener = createCallListener()
                    callListener = listener
                    telephony.listen(listener, PhoneStateListener.LISTEN_CALL_STATE)
                } catch (_: Throwable) {
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun unregisterSystemObservers() {
        if (componentCallbacksRegistered) {
            try { appContext.unregisterComponentCallbacks(componentCallbacks) } catch (_: Throwable) {}
            componentCallbacksRegistered = false
        }
        if (batteryReceiverRegistered) {
            try { appContext.unregisterReceiver(batteryReceiver) } catch (_: Throwable) {}
            batteryReceiverRegistered = false
        }
        callListener?.let { listener ->
            try { telephony.listen(listener, PhoneStateListener.LISTEN_NONE) } catch (_: Throwable) {}
        }
        callListener = null
    }

    private fun currentDisplayRotationDegrees(): Int {
        val rotation = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val dm = appContext.getSystemService(DisplayManager::class.java)
            dm?.getDisplay(android.view.Display.DEFAULT_DISPLAY)?.rotation ?: Surface.ROTATION_0
        } else {
            @Suppress("DEPRECATION")
            windowManager.defaultDisplay?.rotation ?: Surface.ROTATION_0
        }
        return when (rotation) {
            Surface.ROTATION_90 -> 90
            Surface.ROTATION_180 -> 180
            Surface.ROTATION_270 -> 270
            else -> 0
        }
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
                if (start >= 0 && i > start) nalus.add(data.copyOfRange(start, i))
                i += scLen
                start = i
            } else {
                i++
            }
        }
        if (start >= 0 && start < data.size) nalus.add(data.copyOfRange(start, data.size))
        else if (start < 0) nalus.add(data)
        return nalus
    }

    private fun bytesOf(buffer: ByteBuffer): ByteArray {
        val bytes = ByteArray(buffer.remaining())
        buffer.duplicate().get(bytes)
        return bytes
    }

    private fun hasPermission(permission: String): Boolean =
        appContext.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    fun isFeature(): Feature = Feature.WEBCAM
}
