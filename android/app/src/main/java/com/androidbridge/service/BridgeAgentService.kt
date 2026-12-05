package com.androidbridge.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.hardware.display.DisplayManager
import android.media.MediaScannerConnection
import android.media.ThumbnailUtils
import android.net.LocalServerSocket
import android.net.LocalSocket
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.Process
import android.os.SystemClock
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Log
import android.util.Size
import android.view.Display
import android.view.DragAndDropPermissions
import android.view.DragEvent
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.webkit.MimeTypeMap
import android.widget.FrameLayout
import android.widget.TextView
import java.net.URLDecoder
import java.nio.file.Files
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import com.androidbridge.R
import com.androidbridge.features.BatteryHandler
import com.androidbridge.security.DeviceIdentity
import com.androidbridge.shared.BridgePrefs
import com.google.gson.JsonArray
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Section 0 — Shared phone-side transfer & drag-bridge agent.
 *
 * Runs a local TCP server on `127.0.0.1:7788` (reached from Mac via `adb forward tcp:7788 tcp:7788`).
 * Binary frame format:
 *   [1 byte type][4 bytes big-endian length][payload]
 *   - type 0x01: UTF-8 JSON control message
 *   - type 0x02: binary chunk `[4 bytes big-endian requestId][data]`, up to 256 KB per chunk
 */
class BridgeAgentService : Service() {

    companion object {
        private const val TAG = "AndroidBridge/agent"
        private const val ABSTRACT_SOCKET_NAME = "com.androidbridge.agent.v2"
        const val TLS_PORT = 7789
        private const val PROTOCOL_VERSION = 2
        private const val CHUNK_SIZE = 256 * 1024
        private const val MAX_LIST_LIMIT = 2000
        private const val MAX_WALK_DEPTH = 32
        private const val EXTRA_USB_BOOTSTRAP_TOKEN = "usb_bootstrap_token"
        private const val BOOTSTRAP_TTL_MS = 15_000L

        private const val FRAME_JSON: Byte = 0x01
        private const val FRAME_BINARY: Byte = 0x02

        private const val CHANNEL_ID = "bridge_agent"
        private const val NOTIFICATION_ID = 4712

        @Volatile
        var instance: BridgeAgentService? = null

        fun start(context: Context) {
            val intent = Intent(context, BridgeAgentService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, BridgeAgentService::class.java))
        }
    }

    data class DragItemEntry(
        val index: Int,
        val uri: Uri,
        val name: String,
        val mime: String,
        val size: Long,
        val isDir: Boolean,
        val localPath: String? = null,
    )

    data class ActiveDragSession(
        val dragId: String,
        val permissions: DragAndDropPermissions?,
        val items: List<DragItemEntry>,
        val createdAt: Long = System.currentTimeMillis(),
    )

    private val dragSessions = ConcurrentHashMap<String, ActiveDragSession>()
    private val dragExpiryJobs = ConcurrentHashMap<String, Job>()
    private val clients = CopyOnWriteArrayList<ClientSession>()
    @OptIn(ExperimentalCoroutinesApi::class)
    internal val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.IO.limitedParallelism(6))
    private val mainHandler = Handler(Looper.getMainLooper())
    private val overlayHosts = ConcurrentHashMap<Int, DragOverlayHost>()
    private val knownDynamicDisplayIds = ConcurrentHashMap.newKeySet<Int>()
    private var displayListener: DisplayManager.DisplayListener? = null
    private var batteryReceiver: android.content.BroadcastReceiver? = null
    @Volatile private var lastBatterySnap: BatteryHandler.Snapshot? = null

    @Volatile
    private var serverSocket: LocalServerSocket? = null

    @Volatile
    private var tlsServerSocket: SSLServerSocket? = null

    @Volatile
    private var running = false

    @Volatile
    private var dragOutEnabled = false

    /**
     * Display the active Mirror (0, default) or DeX (scrcpy virtual display) session is really
     * driving, as reported by the Mac with `set_active_cast_display`. `-1` = unknown: attach to the
     * default display only, exactly as before.
     */
    @Volatile
    private var activeCastDisplayId: Int = -1

    /** Set while a native drag is in flight so the phone-side session set can be validated. */
    @Volatile
    private var nativeDragActive = false

    @Volatile
    private var pendingNotificationSyncAfterCast = false

    fun consumePendingNotificationSync(): Boolean {
        val pending = pendingNotificationSyncAfterCast
        pendingNotificationSyncAfterCast = false
        return pending
    }

    private val bootstrapLock = Any()
    private var usbBootstrapToken: String = ""
    private var usbBootstrapExpiresAt: Long = 0L
    private val secureRandom = SecureRandom()

    override fun onCreate() {
        super.onCreate()
        instance = this
        createChannel()
        startForegroundNotification()
        startServer()
        registerDisplayWatcher()
        registerBatteryWatcher()
        reconcileDragOverlays()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val token = intent?.getStringExtra(EXTRA_USB_BOOTSTRAP_TOKEN)?.trim().orEmpty()
        if (token.length >= 32) {
            synchronized(bootstrapLock) {
                usbBootstrapToken = token
                usbBootstrapExpiresAt = SystemClock.elapsedRealtime() + BOOTSTRAP_TTL_MS
            }
        }
        startForegroundNotification()
        if (!running) startServer()
        reconcileDragOverlays()
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        running = false
        unregisterBatteryWatcher()
        unregisterDisplayWatcher()
        removeAllDragOverlays()
        try {
            serverSocket?.close()
        } catch (_: Throwable) {
        }
        serverSocket = null
        try {
            tlsServerSocket?.close()
        } catch (_: Throwable) {
        }
        tlsServerSocket = null
        for (c in clients) c.close()
        clients.clear()
        for (job in dragExpiryJobs.values) job.cancel()
        dragExpiryJobs.clear()
        for (s in dragSessions.values) {
            try {
                s.permissions?.release()
            } catch (_: Throwable) {
            }
        }
        dragSessions.clear()
        serviceScope.cancel()
        if (instance === this) instance = null
        super.onDestroy()
    }

    // ------------------------------------------------------------- Drag Bridge Hooks (Part 1)

    fun notifyDragStarted(
        dragId: String,
        mimeTypes: List<String>,
        estimatedCount: Int,
        dropNormX: Double = 0.5,
        dropNormY: Double = 0.08,
        displayId: Int = Display.DEFAULT_DISPLAY,
        displayWidth: Int = 0,
        displayHeight: Int = 0,
    ) {
        val nowMs = System.currentTimeMillis()
        val msg = JsonObject().apply {
            addProperty("type", "drag_started")
            addProperty("dragId", dragId)
            addProperty("estimatedCount", estimatedCount)
            addProperty("dropNormX", dropNormX)
            addProperty("dropNormY", dropNormY)
            addProperty("displayId", displayId)
            addProperty("displayWidth", displayWidth)
            addProperty("displayHeight", displayHeight)
            addProperty("tsMs", nowMs)
            val arr = JsonArray()
            for (m in mimeTypes) arr.add(m)
            add("mimeTypes", arr)
        }
        broadcastJson(msg)
        Log.i(TAG, "[latency] drag_started tsMs=$nowMs dragId=$dragId display=$displayId (${displayWidth}x${displayHeight}) dropNorm=($dropNormX,$dropNormY)")
    }

    fun registerDragPayload(
        dragId: String,
        permissions: DragAndDropPermissions?,
        items: List<DragItemEntry>,
        expectedCount: Int = -1,
    ) {
        dragSessions[dragId]?.permissions?.let {
            try {
                it.release()
            } catch (_: Throwable) {
            }
        }
        dragSessions[dragId] = ActiveDragSession(dragId, permissions, items)
        dragExpiryJobs.remove(dragId)?.cancel()
        dragExpiryJobs[dragId] = serviceScope.launch {
            delay(TimeUnit.MINUTES.toMillis(5))
            releaseDragSession(dragId)
        }

        val arr = JsonArray()
        for (item in items) {
            arr.add(
                JsonObject().apply {
                    addProperty("index", item.index)
                    addProperty("name", item.name)
                    addProperty("mime", item.mime)
                    addProperty("size", item.size)
                    addProperty("isDir", item.isDir)
                },
            )
        }
        val nowMs = System.currentTimeMillis()
        val msg = JsonObject().apply {
            addProperty("type", "drag_payload")
            addProperty("dragId", dragId)
            addProperty("tsMs", nowMs)
            // Honest counts: how many URIs the ClipData actually carried vs how many were described.
            addProperty("expectedCount", if (expectedCount >= 0) expectedCount else items.size)
            addProperty("describedCount", items.size)
            add("items", arr)
        }
        broadcastJson(msg)
        Log.i(TAG, "[latency] drag_payload tsMs=$nowMs dragId=$dragId count=${items.size}")
    }

    fun notifyDragEnded(dragId: String, success: Boolean) {
        val msg = JsonObject().apply {
            addProperty("type", "drag_ended")
            addProperty("dragId", dragId)
            addProperty("success", success)
        }
        broadcastJson(msg)
    }

    fun releaseDragSession(dragId: String) {
        dragExpiryJobs.remove(dragId)?.cancel()
        val removed = dragSessions.remove(dragId) ?: return
        try {
            removed.permissions?.release()
        } catch (_: Throwable) {
        }
        try {
            File(cacheDir, "drag_stage/$dragId").deleteRecursively()
        } catch (_: Throwable) {
        }
    }

    // ------------------------------------------------------------- Dynamic Drag Overlay (BAT-02)

    private fun shouldAttachOverlays(): Boolean =
        dragOutEnabled && (clients.isNotEmpty() || BridgeService.instance?.isScreenMirrorRunning() == true)

    /**
     * Cheap guard used by the cast-state watchers: during a live Mirror/DeX session the existing
     * hosts must not be torn down and rebuilt on every Samsung LTPO refresh change or display echo.
     * Returns true when the current host set already matches the allowed display set.
     */
    fun dragOverlayScopeIsCurrent(): Boolean {
        if (!shouldAttachOverlays()) return overlayHosts.isEmpty()
        if (nativeDragActive) return true
        val dm = getSystemService(DisplayManager::class.java) ?: return false
        val allowed = allowedOverlayDisplayIds(dm)
        return overlayHosts.keys == allowed && overlayHosts.values.all { it.isAttached() }
    }

    /**
     * Displays this host may attach to: the default display (always, for drags started on the phone
     * itself) plus the single display the active Mirror/DeX session is driving. Never "all displays"
     * — that was the source of touch collisions and SurfaceFlinger churn.
     */
    private fun allowedOverlayDisplayIds(dm: DisplayManager): Set<Int> {
        val ids = mutableSetOf(Display.DEFAULT_DISPLAY)
        val target = activeCastDisplayId
        if (target > 0) {
            val display = try {
                dm.getDisplay(target)
            } catch (_: Throwable) {
                null
            }
            if (display != null) ids.add(target)
        }
        return ids
    }

    fun reconcileDragOverlays() {
        if (shouldAttachOverlays()) {
            // No-op when the receivers already sit on exactly the allowed displays: repeated calls
            // from display echoes / refresh changes must never rebuild overlay windows.
            if (dragOverlayScopeIsCurrent()) return
            ensureDragOverlaysWithRetries()
        } else {
            removeAllDragOverlays()
        }
    }

    fun ensureDragOverlaysWithRetries() {
        ensureDragOverlays()
        for (delayMs in longArrayOf(250L, 800L, 2000L)) {
            mainHandler.postDelayed({ ensureDragOverlays() }, delayMs)
        }
    }

    private fun discoverCandidateDisplays(dm: DisplayManager): List<Display> {
        val found = LinkedHashMap<Int, Display>()
        fun record(d: Display?) {
            if (d != null) {
                found[d.displayId] = d
            }
        }
        try {
            for (d in dm.displays) record(d)
        } catch (_: Throwable) {
        }
        try {
            for (d in dm.getDisplays(DisplayManager.DISPLAY_CATEGORY_PRESENTATION)) record(d)
        } catch (_: Throwable) {
        }
        try {
            for (d in dm.getDisplays("android.hardware.display.category.ALL_INCLUDING_DISABLED")) record(d)
        } catch (_: Throwable) {
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                val allWin = BridgeAccessibilityService.instance?.windowsOnAllDisplays
                if (allWin != null) {
                    for (i in 0 until allWin.size()) {
                        val did = allWin.keyAt(i)
                        record(dm.getDisplay(did))
                    }
                }
            } catch (_: Throwable) {
            }
        }
        for (did in knownDynamicDisplayIds.toList()) {
            try {
                record(dm.getDisplay(did))
            } catch (_: Throwable) {
            }
        }
        return found.values.toList()
    }

    private fun attachOverlaysOnMainSync(): Boolean {
        if (!shouldAttachOverlays()) {
            for ((_, host) in overlayHosts) host.detach()
            overlayHosts.clear()
            return false
        }
        val canDraw = Settings.canDrawOverlays(this)
        if (!canDraw) {
            broadcastJson(
                JsonObject().apply {
                    addProperty("type", "agent_status")
                    addProperty("canDrawOverlays", false)
                },
            )
            Log.w(TAG, "DRAG_OVERLAY_MISSING_PERMISSION: canDrawOverlays=false")
            return false
        }
        val dm = getSystemService(DisplayManager::class.java) ?: return false
        val activeIds = mutableSetOf<Int>()
        val allowed = allowedOverlayDisplayIds(dm)
        for (display in discoverCandidateDisplays(dm)) {
            val id = display.displayId
            // Scoped to the active cast session: default display + the one Mirror/DeX display.
            // Every other display is skipped so SurfaceFlinger never churns and no touch is stolen.
            if (!allowed.contains(id)) continue
            activeIds.add(id)
            val existing = overlayHosts[id]
            if (existing != null && !existing.isAttached()) {
                existing.detach()
                overlayHosts.remove(id)
            }
            if (!overlayHosts.containsKey(id)) {
                try {
                    val host = DragOverlayHost(display)
                    host.attach()
                    overlayHosts[id] = host
                } catch (t: Throwable) {
                    Log.w(TAG, "Overlay attach skipped on display $id: ${t.message}")
                }
            }
        }
        for ((id, host) in overlayHosts.entries.toList()) {
            if (!activeIds.contains(id)) {
                host.detach()
                overlayHosts.remove(id)
            }
        }
        val attachedArr = JsonArray()
        for (id in overlayHosts.keys.sorted()) attachedArr.add(id)
        broadcastJson(
            JsonObject().apply {
                addProperty("type", "agent_status")
                addProperty("canDrawOverlays", true)
                add("overlayDisplayIds", attachedArr)
            },
        )
        return overlayHosts.isNotEmpty()
    }

    /** True when at least one drag receiver is live (used to de-duplicate drag events). */
    fun hasActiveDragOverlayHosts(): Boolean = overlayHosts.isNotEmpty()

    fun ensureDragOverlays() {
        mainHandler.post {
            attachOverlaysOnMainSync()
        }
    }

    private fun removeAllDragOverlays() {
        mainHandler.post {
            for ((_, host) in overlayHosts) host.detach()
            overlayHosts.clear()
        }
    }

    private fun registerDisplayWatcher() {
        val dm = getSystemService(DisplayManager::class.java) ?: return
        val listener = object : DisplayManager.DisplayListener {
            override fun onDisplayAdded(displayId: Int) {
                if (displayId != Display.DEFAULT_DISPLAY) return
                if (BridgeService.instance?.isExternalCastActive() == true) return
                knownDynamicDisplayIds.add(displayId)
                Log.i(TAG, "DisplayListener.onDisplayAdded displayId=$displayId")
                ensureDragOverlaysWithRetries()
            }
            override fun onDisplayRemoved(displayId: Int) {
                knownDynamicDisplayIds.remove(displayId)
                mainHandler.post {
                    overlayHosts.remove(displayId)?.detach()
                }
            }
            override fun onDisplayChanged(displayId: Int) {
                // RC-JITTER-4: Ignore virtual displays, active external casts, and routine Samsung LTPO VRR
                // refresh-rate/brightness steps when overlays are disabled or this display already has an attached host.
                if (displayId != Display.DEFAULT_DISPLAY) return
                if (BridgeService.instance?.isExternalCastActive() == true) return
                if (!shouldAttachOverlays()) return
                if (overlayHosts[displayId]?.isAttached() == true) return
                knownDynamicDisplayIds.add(displayId)
                ensureDragOverlays()
            }
        }
        displayListener = listener
        dm.registerDisplayListener(listener, mainHandler)
    }

    private fun unregisterDisplayWatcher() {
        val listener = displayListener ?: return
        displayListener = null
        try {
            getSystemService(DisplayManager::class.java)?.unregisterDisplayListener(listener)
        } catch (_: Throwable) {
        }
    }

    private fun registerBatteryWatcher() {
        if (batteryReceiver != null) return
        val r = object : android.content.BroadcastReceiver() {
            override fun onReceive(ctx: Context?, intent: Intent?) {
                if (intent?.action != Intent.ACTION_BATTERY_CHANGED) return
                val snap = BatteryHandler.parse(intent) ?: return
                if (snap == lastBatterySnap) return
                lastBatterySnap = snap
                broadcastBatterySnapshot(snap)
            }
        }
        batteryReceiver = r
        val filter = android.content.IntentFilter(Intent.ACTION_BATTERY_CHANGED)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(r, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                registerReceiver(r, filter)
            }
        } catch (_: Throwable) {
        }
    }

    private fun unregisterBatteryWatcher() {
        val r = batteryReceiver ?: return
        batteryReceiver = null
        try { unregisterReceiver(r) } catch (_: Throwable) {}
    }

    fun broadcastBatterySnapshot(snap: BatteryHandler.Snapshot) {
        lastBatterySnap = snap
        val msg = JsonObject().apply {
            addProperty("type", "battery")
            addProperty("level", snap.level)
            addProperty("charging", snap.charging)
            addProperty("plugged", snap.plugged)
            addProperty("tsMs", System.currentTimeMillis())
        }
        broadcastJson(msg)
    }

    /**
     * One drag receiver per display. Lifecycle rules:
     * - Idle: 1x1, alpha 0.01, not focusable — no SurfaceFlinger cost, no touch impact.
     * - While a drag is in progress: still 1x1 so an in-phone drag is never intercepted.
     * - Only on an explicit `capture_drag_drop` from the Mac (cursor left the Mirror/DeX window)
     *   does it grow to MATCH_PARENT so the injected release lands on it and `ACTION_DROP` exposes
     *   the complete `ClipData`.
     */
    private inner class DragOverlayHost(private val display: Display) {
        val displayId: Int = display.displayId
        private val ctx: Context = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                createWindowContext(display, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, null)
            } catch (_: Throwable) {
                createDisplayContext(display).createWindowContext(WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, null)
            }
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            createDisplayContext(display).createWindowContext(WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, null)
        } else if (display.displayId == Display.DEFAULT_DISPLAY) {
            this@BridgeAgentService
        } else {
            createDisplayContext(display)
        }
        private val wm: WindowManager = ctx.getSystemService(WindowManager::class.java)
        private val density: Float = ctx.resources.displayMetrics.density
        private fun dp(v: Int): Int = (v * density).toInt()

        private val container = FrameLayout(ctx).apply {
            setBackgroundColor(Color.argb(3, 0, 0, 0))
            alpha = 0.01f
        }
        private var params: WindowManager.LayoutParams = makeIdleParams()
        private var attached = false
        private var activeDragId = ""

        private fun displaySizePx(): Pair<Int, Int> {
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val b = wm.currentWindowMetrics.bounds
                b.width() to b.height()
            } else {
                val m = ctx.resources.displayMetrics
                m.widthPixels to m.heightPixels
            }
        }

        private fun makeIdleParams(): WindowManager.LayoutParams =
            WindowManager.LayoutParams(
                1,
                1,
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT,
            ).apply {
                gravity = Gravity.TOP or Gravity.START
                x = 0
                y = 0
            }

        private fun makeFullCaptureParams(): WindowManager.LayoutParams =
            WindowManager.LayoutParams(
                WindowManager.LayoutParams.MATCH_PARENT,
                WindowManager.LayoutParams.MATCH_PARENT,
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT,
            ).apply {
                gravity = Gravity.TOP or Gravity.START
                x = 0
                y = 0
                // Fully transparent: the capture surface must be invisible, not a 15% tint over the cast.
                alpha = 0.01f
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
                } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                }
            }

        /**
         * Grows the host to MATCH_PARENT and only then acknowledges. `onArmed(true)` is invoked
         * strictly after the window is attached with the new layout, so the Mac never injects a
         * release into a host that cannot receive it; `onArmed(false)` reports the failure.
         */
        fun armFullScreenCapture(dragId: String, onArmed: (Boolean) -> Unit) {
            mainHandler.post {
                if (!attached || !container.isAttachedToWindow) {
                    onArmed(false)
                    return@post
                }
                if (activeDragId.isNotEmpty() && activeDragId != dragId) {
                    // Another drag owns this display; do not steal it.
                    onArmed(false)
                    return@post
                }
                params = makeFullCaptureParams()
                try {
                    wm.updateViewLayout(container, params)
                    container.requestLayout()
                } catch (t: Throwable) {
                    Log.w(TAG, "DragOverlayHost arm failed on display=$displayId: ${t.message}")
                    onArmed(false)
                    return@post
                }
                // Wait for layout + input-region commit (2 vsync frames at 120 Hz ≈ 17 ms; 48 ms is a
                // safe floor at any refresh rate) before telling the Mac it may release.
                mainHandler.postDelayed({
                    val ready = attached && container.isAttachedToWindow &&
                        (container.width > 0 || params.width == WindowManager.LayoutParams.MATCH_PARENT)
                    Log.i(TAG, "DragOverlayHost armed display=$displayId dragId=$dragId ready=$ready")
                    onArmed(ready)
                }, 48L)
            }
        }

        fun shrinkToIdle() {
            mainHandler.post {
                if (!attached) return@post
                container.alpha = 0.01f
                params = makeIdleParams()
                try {
                    wm.updateViewLayout(container, params)
                } catch (_: Throwable) {
                }
            }
        }

        private fun normalizedDropCenter(): Pair<Double, Double> {
            val (_, hPx) = displaySizePx()
            val h = maxOf(hPx.toDouble(), 1.0)
            val centerY = dp(72).toDouble() + dp(64).toDouble() / 2.0
            val normY = (centerY / h).coerceIn(0.04, 0.25)
            return 0.5 to normY
        }

        fun isAttached(): Boolean = attached && container.isAttachedToWindow

        fun matchesDrag(dragId: String): Boolean = dragId.isNotEmpty() && activeDragId == dragId

        fun attach() {
            if (attached) return
            container.setOnDragListener { _, event -> onDragEvent(event) }
            wm.addView(container, params)
            attached = true
            Log.i(TAG, "DragOverlayHost attached on display=$displayId (idle 1x1)")
        }

        fun detach() {
            if (!attached) return
            attached = false
            try {
                wm.removeViewImmediate(container)
            } catch (_: Throwable) {
            }
        }

        private fun onDragEvent(event: DragEvent): Boolean {
            return when (event.action) {
                DragEvent.ACTION_DRAG_STARTED -> {
                    val dragId = UUID.randomUUID().toString()
                    activeDragId = dragId
                    val desc = event.clipDescription
                    val mimes = mutableListOf<String>()
                    if (desc != null) {
                        for (i in 0 until desc.mimeTypeCount) mimes.add(desc.getMimeType(i))
                    }
                    // Metadata only: ClipData here may be empty on Samsung. The URI count is unknown
                    // until ACTION_DROP, so report 0 and let the Mac stay honest about the count.
                    val (nx, ny) = normalizedDropCenter()
                    val (dw, dh) = displaySizePx()
                    nativeDragActive = true
                    notifyDragStarted(dragId, mimes, 0, nx, ny, displayId, dw, dh)
                    Log.i(TAG, "overlay ACTION_DRAG_STARTED display=$displayId (${dw}x${dh}) dragId=$dragId mimes=$mimes")
                    true
                }

                DragEvent.ACTION_DRAG_ENTERED, DragEvent.ACTION_DRAG_EXITED -> true

                DragEvent.ACTION_DROP -> {
                    val dragId = activeDragId.ifEmpty { UUID.randomUUID().toString() }
                    shrinkToIdle()
                    val clip = event.clipData
                    if (clip == null || clip.itemCount == 0) {
                        notifyDropFailed(dragId, "empty_clip")
                        return false
                    }

                    // Transient URI grants must be taken while still inside onDragEvent, or the
                    // URIs become unreadable the moment the source app finishes its drag.
                    val permissions = try {
                        requestDragAndDropPermissions(event)
                    } catch (t: Throwable) {
                        Log.w(TAG, "requestDragAndDropPermissions failed: ${t.message}")
                        null
                    }
                    if (permissions == null) {
                        // Without a grant the URIs cannot be streamed later; still describe them so
                        // the Mac shows a real reason rather than a silent no-op.
                        Log.w(TAG, "ACTION_DROP has no DragAndDropPermissions for dragId=$dragId")
                    }

                    // UI thread work only: snapshot the URIs. No query(), no openFileDescriptor(),
                    // no file copying here — 70+ items must not stall the input thread.
                    val uris = ArrayList<Uri>(clip.itemCount)
                    for (i in 0 until clip.itemCount) {
                        val uri = clip.getItemAt(i)?.uri
                        if (uri != null) uris.add(uri)
                    }
                    if (uris.isEmpty()) {
                        releasePermissionsQuietly(permissions)
                        notifyDropFailed(dragId, "no_uri_items")
                        return false
                    }

                    serviceScope.launch {
                        val items = describeDropUris(uris)
                        if (items.isEmpty()) {
                            releasePermissionsQuietly(permissions)
                            notifyDropFailed(dragId, "unreadable_items")
                            return@launch
                        }
                        registerDragPayload(dragId, permissions, items, expectedCount = uris.size)
                        if (items.size < uris.size) {
                            Log.w(TAG, "ACTION_DROP resolved ${items.size}/${uris.size} URIs dragId=$dragId")
                        }
                    }
                    true
                }

                DragEvent.ACTION_DRAG_ENDED -> {
                    shrinkToIdle()
                    val dragId = activeDragId
                    activeDragId = ""
                    nativeDragActive = false
                    if (dragId.isNotEmpty()) {
                        notifyDragEnded(dragId, event.result)
                    }
                    true
                }

                else -> true
            }
        }
    }

    private fun releasePermissionsQuietly(permissions: DragAndDropPermissions?) {
        try {
            permissions?.release()
        } catch (_: Throwable) {
        }
    }

    private fun notifyDropFailed(dragId: String, reasonCode: String) {
        Log.w(TAG, "drag drop failed dragId=$dragId reason=$reasonCode")
        broadcastJson(
            JsonObject().apply {
                addProperty("type", "drag_failed")
                addProperty("dragId", dragId)
                addProperty("reason_code", reasonCode)
            },
        )
    }

    /**
     * Metadata-only description of dropped URIs, run on `Dispatchers.IO`.
     *
     * Deliberately does NOT open or stage file contents: 70+ files must never be copied to
     * `cacheDir` before the user drops them in Finder. Content is streamed later, one item at a
     * time, through the existing `fetch` path keyed by (dragId, index).
     */
    private fun describeDropUris(uris: List<Uri>): List<DragItemEntry> {
        val out = ArrayList<DragItemEntry>(uris.size)
        uris.forEachIndexed { index, uri ->
            var name = uri.lastPathSegment?.substringAfterLast('/')?.ifBlank { null } ?: "item_$index"
            var size = 0L
            var mime = try {
                contentResolver.getType(uri)
            } catch (_: Throwable) {
                null
            } ?: "application/octet-stream"
            var isDir = mime == DocumentsContract.Document.MIME_TYPE_DIR
            var localPath: String? = null

            val direct = try {
                resolveUriToLocalFile(uri)
            } catch (_: Throwable) {
                null
            }

            if (direct != null && direct.exists()) {
                name = direct.name
                isDir = direct.isDirectory
                size = if (direct.isFile) direct.length() else 0L
                mime = guessMime(direct)
                localPath = direct.canonicalPath
            } else {
                try {
                    val proj = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
                    contentResolver.query(uri, proj, null, null, null)?.use { c ->
                        if (c.moveToFirst()) {
                            val nIdx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                            if (nIdx >= 0) c.getString(nIdx)?.takeIf { it.isNotBlank() }?.let { name = it }
                            val sIdx = c.getColumnIndex(OpenableColumns.SIZE)
                            if (sIdx >= 0 && !c.isNull(sIdx)) size = c.getLong(sIdx)
                        }
                    }
                } catch (_: Throwable) {
                }
            }

            out.add(
                DragItemEntry(
                    index = index,
                    uri = uri,
                    name = name,
                    mime = mime,
                    size = size,
                    isDir = isDir,
                    localPath = localPath,
                ),
            )
        }
        return out
    }

    // ------------------------------------------------------- Share fallback staging (kept intact)
    //
    // Share -> AndroidBridge delivers URIs through an Activity intent, whose read grant is
    // activity-scoped: it can be revoked as soon as the sending activity finishes. Those items must
    // therefore be captured while the grant is alive. The *direct drag* path never does this — it
    // keeps lazily addressable (dragId, index) items and streams them on demand.

    private data class PendingDropUri(
        val index: Int,
        val uri: Uri,
        val name: String,
        val mime: String,
        val size: Long,
        val isDir: Boolean,
        val localFile: File?,
        val openPfd: ParcelFileDescriptor?,
    )

    private fun capturePendingDropUri(index: Int, uri: Uri): PendingDropUri {
        var name = uri.lastPathSegment?.substringAfterLast('/')?.ifBlank { null } ?: "file_$index"
        var size = 0L
        var mime = try { contentResolver.getType(uri) } catch (_: Throwable) { null } ?: "application/octet-stream"
        var isDir = mime == DocumentsContract.Document.MIME_TYPE_DIR
        var localFile: File? = resolveUriToLocalFile(uri)
        var openPfd: ParcelFileDescriptor? = null

        if (localFile != null && localFile.exists()) {
            name = localFile.name
            isDir = localFile.isDirectory
            size = if (localFile.isFile) localFile.length() else 0L
            mime = guessMime(localFile)
        } else {
            try {
                val proj = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE, MediaStore.MediaColumns.DATA)
                contentResolver.query(uri, proj, null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        val nIdx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (nIdx >= 0) c.getString(nIdx)?.takeIf { it.isNotBlank() }?.let { name = it }
                        val sIdx = c.getColumnIndex(OpenableColumns.SIZE)
                        if (sIdx >= 0 && !c.isNull(sIdx)) size = c.getLong(sIdx)
                        val dIdx = c.getColumnIndex(MediaStore.MediaColumns.DATA)
                        if (dIdx >= 0) {
                            val p = c.getString(dIdx)
                            if (!p.isNullOrBlank()) {
                                val f = File(p)
                                if (f.exists()) {
                                    localFile = f
                                    isDir = f.isDirectory
                                    if (f.isFile) size = f.length()
                                    mime = guessMime(f)
                                }
                            }
                        }
                    }
                }
            } catch (_: Throwable) {
            }

            // Share grants can be revoked the moment the source activity finishes, so hold a real
            // read descriptor (not the URI) whenever the item is not a direct file path. Directories
            // are walked from their tree URI instead.
            if (localFile == null && !isDir) {
                openPfd = try {
                    contentResolver.openFileDescriptor(uri, "r")
                } catch (t: Throwable) {
                    Log.w(TAG, "share capture: openFileDescriptor failed for ${uri.lastPathSegment}: ${t.message}")
                    null
                }
            }
        }

        return PendingDropUri(index, uri, name, mime, size, isDir, localFile, openPfd)
    }

    private fun finalizePendingDropUri(dragId: String, p: PendingDropUri): DragItemEntry {
        var localFile = p.localFile
        var size = p.size
        val pfd = p.openPfd
        if (pfd != null) {
            try {
                val stageDir = File(cacheDir, "drag_stage/$dragId").apply { mkdirs() }
                val safeName = p.name.replace(Regex("[\\/:*?\"<>|]"), "_")
                val staged = File(stageDir, "${p.index}_$safeName")
                ParcelFileDescriptor.AutoCloseInputStream(pfd).use { ins ->
                    FileOutputStream(staged).use { fos -> ins.copyTo(fos) }
                }
                if (staged.exists() && staged.length() > 0L) {
                    localFile = staged
                    size = staged.length()
                }
            } catch (t: Throwable) {
                Log.w(TAG, "share capture: staging failed for item ${p.index}: ${t.message}")
                try { pfd.close() } catch (_: Throwable) {}
            }
        }

        return DragItemEntry(
            index = p.index,
            uri = p.uri,
            name = p.name,
            mime = p.mime,
            size = size,
            isDir = p.isDir,
            localPath = localFile?.canonicalPath,
        )
    }

    private fun resolveUriToLocalFile(uri: Uri): File? {
        if (uri.scheme == "file") {
            return uri.path?.let { File(it) }?.takeIf { it.exists() }
        }
        val primaryRoot = Environment.getExternalStorageDirectory()?.canonicalPath ?: "/storage/emulated/0"
        try {
            if (DocumentsContract.isDocumentUri(this, uri)) {
                val docId = DocumentsContract.getDocumentId(uri)
                if (docId.startsWith("primary:")) {
                    val f = File(primaryRoot, docId.removePrefix("primary:"))
                    if (f.exists()) return f
                } else if (docId.contains(":")) {
                    val vol = docId.substringBefore(":")
                    val rel = docId.substringAfter(":")
                    val f = File("/storage/$vol/$rel")
                    if (f.exists()) return f
                }
            }
        } catch (_: Throwable) {
        }
        val decodedPath = try { URLDecoder.decode(uri.path ?: "", "UTF-8") } catch (_: Throwable) { uri.path ?: "" }
        val candidates = mutableListOf<String>()
        val userIdPrefix = Regex("^\\d+/")
        for (prefix in listOf("/device_storage/", "/external_files/", "/external/", "/my_files/", "/storage_root/")) {
            val idx = decodedPath.indexOf(prefix)
            if (idx >= 0) {
                val tail = decodedPath.substring(idx + prefix.length)
                candidates.add("$primaryRoot/$tail")
                if (userIdPrefix.containsMatchIn(tail)) {
                    candidates.add("$primaryRoot/" + tail.replaceFirst(userIdPrefix, ""))
                    candidates.add("/storage/emulated/$tail")
                }
            }
        }
        val emuIdx = decodedPath.indexOf("/storage/emulated/")
        if (emuIdx >= 0) candidates.add(decodedPath.substring(emuIdx))
        for (c in candidates) {
            val safe = resolveSafePath(c)
            if (safe != null && safe.exists()) return safe
        }
        return null
    }

    fun broadcastJson(json: JsonObject) {
        for (client in clients) {
            client.sendJson(json)
        }
    }

    fun broadcastRawJson(rawJson: String) {
        val parsed = try {
            JsonParser.parseString(rawJson).takeIf { it.isJsonObject }?.asJsonObject
        } catch (_: Throwable) {
            null
        } ?: return
        broadcastJson(parsed)
    }

    /**
     * Instant zero-download handoff for Share -> AndroidBridge (ACTION_SEND / ACTION_SEND_MULTIPLE):
     * resolves ALL shared URIs (1, 10, 100+ — even across scrolled pages) and pops Mac's lazy
     * DragReadyChip immediately without upfront file copying.
     */
    fun offerSharedUrisToMac(uris: List<Uri>): Boolean {
        if (uris.isEmpty() || clients.isEmpty()) return false
        val t0 = SystemClock.elapsedRealtime()
        // Capture any non-path content:// URIs synchronously on the calling thread before the
        // Activity finishes and transient URI read grants could be revoked.
        val resolvedFiles = LinkedHashMap<String, File>()
        val pendingFallback = mutableListOf<PendingDropUri>()
        uris.forEachIndexed { idx, uri ->
            var local = resolveUriToLocalFile(uri)
            if (local == null) {
                try {
                    contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.DATA), null, null, null)?.use { c ->
                        if (c.moveToFirst()) {
                            val p = c.getString(0)
                            if (!p.isNullOrBlank()) {
                                local = resolveSafePath(p)?.takeIf { it.exists() }
                            }
                        }
                    }
                } catch (_: Throwable) {
                }
            }
            if (local != null && local!!.exists()) {
                resolvedFiles[local!!.canonicalPath] = local!!
            } else {
                pendingFallback.add(capturePendingDropUri(idx, uri))
            }
        }
        if (resolvedFiles.isEmpty() && pendingFallback.isEmpty()) return false

        serviceScope.launch {
            val allFiles = LinkedHashMap<String, File>(resolvedFiles)
            val virtualItems = mutableListOf<DragItemEntry>()
            val dragId = "share_${UUID.randomUUID()}"
            for (p in pendingFallback) {
                val entry = finalizePendingDropUri(dragId, p)
                val lp = entry.localPath?.let { File(it) }?.takeIf { it.exists() }
                if (lp != null) {
                    allFiles[lp.canonicalPath] = lp
                } else {
                    virtualItems.add(entry)
                }
            }
            val elapsed = SystemClock.elapsedRealtime() - t0
            if (virtualItems.isEmpty() && allFiles.isNotEmpty()) {
                val list = allFiles.values.toList()
                val first = list.first()
                val parentDir = if (first.isDirectory) first.canonicalPath else (first.parentFile?.canonicalPath ?: "/sdcard")
                val itemsArr = JsonArray()
                for (f in list) {
                    itemsArr.add(
                        JsonObject().apply {
                            addProperty("path", f.canonicalPath)
                            addProperty("name", f.name)
                            addProperty("size", if (f.isFile) f.length() else 0L)
                            addProperty("isDir", f.isDirectory)
                            addProperty("mime", guessMime(f))
                        },
                    )
                }
                Log.i(TAG, "offerSharedUrisToMac resolved=${list.size}/${uris.size} in ${elapsed}ms")
                broadcastJson(
                    JsonObject().apply {
                        addProperty("type", "resolved_file_send")
                        addProperty("found", true)
                        addProperty("action", "send")
                        addProperty("path", first.canonicalPath)
                        addProperty("parentDir", parentDir)
                        addProperty("name", first.name)
                        addProperty("size", if (first.isFile) first.length() else 0L)
                        addProperty("isDir", first.isDirectory)
                        addProperty("mime", guessMime(first))
                        add("items", itemsArr)
                    },
                )
            } else {
                val combined = mutableListOf<DragItemEntry>()
                var idx = 0
                for (f in allFiles.values) {
                    combined.add(
                        DragItemEntry(
                            index = idx++,
                            uri = Uri.fromFile(f),
                            name = f.name,
                            mime = guessMime(f),
                            size = if (f.isFile) f.length() else 0L,
                            isDir = f.isDirectory,
                            localPath = f.canonicalPath,
                        ),
                    )
                }
                for (v in virtualItems) {
                    combined.add(v.copy(index = idx++))
                }
                Log.i(TAG, "offerSharedUrisToMac staged=${combined.size}/${uris.size} in ${elapsed}ms")
                registerDragPayload(dragId, null, combined)
            }
        }
        return true
    }

    private fun computeHmacSha256Hex(secret: String, message: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret.toByteArray(Charsets.UTF_8), "HmacSHA256"))
        return mac.doFinal(message.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
    }

    private interface AgentTransport {
        val inputStream: InputStream
        val outputStream: OutputStream
        val isTls: Boolean
        fun setSoTimeout(timeoutMs: Int)
        fun close()
    }

    private class LocalSocketTransport(private val socket: LocalSocket) : AgentTransport {
        override val inputStream: InputStream get() = socket.inputStream
        override val outputStream: OutputStream get() = socket.outputStream
        override val isTls: Boolean = false
        override fun setSoTimeout(timeoutMs: Int) { socket.soTimeout = timeoutMs }
        override fun close() { try { socket.close() } catch (_: Throwable) {} }
    }

    private class SslSocketTransport(private val socket: SSLSocket) : AgentTransport {
        override val inputStream: InputStream get() = socket.inputStream
        override val outputStream: OutputStream get() = socket.outputStream
        override val isTls: Boolean = true
        override fun setSoTimeout(timeoutMs: Int) { socket.soTimeout = timeoutMs }
        override fun close() { try { socket.close() } catch (_: Throwable) {} }
    }

    private fun verifyAuth(mode: String, nonce: String, providedHmac: String, allowUsbBootstrap: Boolean): Boolean {
        if (providedHmac.length != 64) return false
        return when (mode) {
            "paired" -> {
                val key = BridgePrefs.pairedToken(this)
                if (key.isBlank()) return false
                val expected = computeHmacSha256Hex(key, nonce)
                MessageDigest.isEqual(expected.toByteArray(Charsets.UTF_8), providedHmac.lowercase().toByteArray(Charsets.UTF_8))
            }
            "usb_bootstrap" -> {
                if (!allowUsbBootstrap) return false
                val token = synchronized(bootstrapLock) {
                    if (usbBootstrapToken.isNotEmpty() && SystemClock.elapsedRealtime() <= usbBootstrapExpiresAt) {
                        usbBootstrapToken
                    } else {
                        usbBootstrapToken = ""
                        ""
                    }
                }
                if (token.isEmpty()) return false
                val expected = computeHmacSha256Hex(token, nonce)
                val ok = MessageDigest.isEqual(expected.toByteArray(Charsets.UTF_8), providedHmac.lowercase().toByteArray(Charsets.UTF_8))
                if (ok) {
                    synchronized(bootstrapLock) {
                        usbBootstrapToken = ""
                        usbBootstrapExpiresAt = 0L
                    }
                }
                ok
            }
            else -> false
        }
    }

    // ------------------------------------------------------------- Abstract UNIX + Wi-Fi TLS Dual-Lane Server (SEC-01 & Part 5A)

    private fun startServer() {
        running = true
        serviceScope.launch(Dispatchers.IO) {
            try {
                val ss = LocalServerSocket(ABSTRACT_SOCKET_NAME)
                serverSocket = ss
                Log.i(TAG, "BridgeAgentService listening on localabstract:$ABSTRACT_SOCKET_NAME")
                while (running) {
                    val socket = try {
                        ss.accept()
                    } catch (_: Throwable) {
                        if (!running) break else continue
                    }
                    val uid = try { socket.peerCredentials.uid } catch (_: Throwable) { -1 }
                    if (uid != 2000 && uid != 0 && uid != Process.myUid()) {
                        Log.w(TAG, "SEC-01 rejected unauthorized localabstract peer uid=$uid")
                        try { socket.close() } catch (_: Throwable) {}
                        continue
                    }
                    val session = ClientSession(LocalSocketTransport(socket))
                    serviceScope.launch { session.runLoop() }
                }
            } catch (t: Throwable) {
                Log.e(TAG, "agent server failed: ${t.message}")
            }
        }
        startTlsServer()
    }

    private fun startTlsServer() {
        serviceScope.launch(Dispatchers.IO) {
            try {
                val sslCtx = DeviceIdentity.sslContext(this@BridgeAgentService) ?: run {
                    Log.e(TAG, "Part 5A TLS listener skipped: DeviceIdentity sslContext unavailable")
                    return@launch
                }
                val factory = sslCtx.serverSocketFactory
                val ss = (factory.createServerSocket(TLS_PORT, 16, InetAddress.getByName("0.0.0.0")) as SSLServerSocket).apply {
                    reuseAddress = true
                }
                tlsServerSocket = ss
                Log.i(TAG, "BridgeAgentService Wi-Fi TLS listening on 0.0.0.0:$TLS_PORT")
                while (running) {
                    val rawSocket = try {
                        ss.accept() as SSLSocket
                    } catch (_: Throwable) {
                        if (!running) break else continue
                    }
                    serviceScope.launch(Dispatchers.IO) {
                        try {
                            rawSocket.soTimeout = 5_000
                            rawSocket.startHandshake()
                            val session = ClientSession(SslSocketTransport(rawSocket))
                            session.runLoop()
                        } catch (t: Throwable) {
                            Log.w(TAG, "Part 5A Wi-Fi TLS client rejected: ${t.message}")
                            try { rawSocket.close() } catch (_: Throwable) {}
                        }
                    }
                }
            } catch (t: Throwable) {
                Log.e(TAG, "Part 5A Wi-Fi TLS server failed: ${t.message}")
            }
        }
    }

    // ------------------------------------------------------------- Allowed Storage Roots (SEC-02)

    private fun allowedStorageRoots(): List<Pair<String, File>> {
        val roots = mutableListOf<Pair<String, File>>()
        val primary = Environment.getExternalStorageDirectory()
        if (primary != null && primary.exists()) {
            roots.add("Internal Storage" to primary.canonicalFile)
        }
        val storageDir = File("/storage")
        storageDir.listFiles()?.forEach { candidate ->
            val name = candidate.name
            if (name != "emulated" && name != "self" && candidate.isDirectory && candidate.canRead()) {
                try {
                    roots.add("SD Card ($name)" to candidate.canonicalFile)
                } catch (_: Throwable) {
                }
            }
        }
        return roots
    }

    private fun hasSymlinkComponent(root: File, candidate: File): Boolean {
        var cur: File? = candidate
        val rootAbs = root.canonicalPath
        while (cur != null) {
            if (cur.exists() && Files.isSymbolicLink(cur.toPath())) return true
            val curCanon = try { cur.canonicalPath } catch (_: Throwable) { break }
            if (curCanon == rootAbs) break
            cur = cur.parentFile
        }
        return false
    }

    private fun resolveSafePath(rawPath: String): File? {
        if (rawPath.isBlank() || rawPath.contains('\u0000')) return null
        return try {
            val primary = Environment.getExternalStorageDirectory()
            val normalized = if (rawPath.startsWith("/sdcard")) {
                primary.canonicalPath + rawPath.removePrefix("/sdcard")
            } else {
                rawPath
            }
            val candidate = File(normalized)
            if (candidate.exists() && Files.isSymbolicLink(candidate.toPath())) return null
            val canonical = candidate.canonicalFile
            val dataDirCanon = try { applicationInfo.dataDir.let { File(it).canonicalPath } } catch (_: Throwable) { "" }
            if (dataDirCanon.isNotEmpty() && (canonical.path == dataDirCanon || canonical.path.startsWith("$dataDirCanon/"))) {
                return null
            }
            val allowedRoots = allowedStorageRoots().map { it.second }
            val matchingRoot = allowedRoots.firstOrNull { root ->
                val rp = root.canonicalPath
                canonical.path == rp || canonical.path.startsWith("$rp/")
            } ?: return null
            if (hasSymlinkComponent(matchingRoot, candidate)) return null
            canonical
        } catch (_: Throwable) {
            null
        }
    }

    private fun guessMime(file: File): String {
        if (file.isDirectory) return "inode/directory"
        val ext = file.extension.lowercase()
        if (ext.isEmpty()) return "application/octet-stream"
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
    }

    // ------------------------------------------------------------- Per-Client Framing Session

    private inner class ClientSession(private val transport: AgentTransport) {
        private val input = DataInputStream(BufferedInputStream(transport.inputStream, 65536))
        private val output = DataOutputStream(BufferedOutputStream(transport.outputStream, 65536))
        private val writeLock = Any()
        private val cancelledIds = ConcurrentHashMap.newKeySet<Int>()
        private val activePushes = ConcurrentHashMap<Int, PushState>()
        private val closed = AtomicBoolean(false)
        private val reusableReadBuf = ByteArray(CHUNK_SIZE)
        @Volatile private var authenticated = false

        fun sendJson(obj: JsonObject) {
            val bytes = obj.toString().toByteArray(Charsets.UTF_8)
            synchronized(writeLock) {
                if (closed.get()) return
                try {
                    output.writeByte(FRAME_JSON.toInt())
                    output.writeInt(bytes.size)
                    output.write(bytes)
                    output.flush()
                } catch (_: Throwable) {
                    close()
                }
            }
        }

        fun sendBinaryChunk(requestId: Int, data: ByteArray, length: Int) {
            synchronized(writeLock) {
                if (closed.get()) return
                try {
                    output.writeByte(FRAME_BINARY.toInt())
                    output.writeInt(4 + length)
                    output.writeInt(requestId)
                    output.write(data, 0, length)
                    output.flush()
                } catch (_: Throwable) {
                    close()
                }
            }
        }

        fun sendError(id: Int, code: String, message: String) {
            sendJson(
                JsonObject().apply {
                    addProperty("type", "error")
                    addProperty("id", id)
                    addProperty("code", code)
                    addProperty("message", message)
                },
            )
        }

        fun close() {
            if (!closed.compareAndSet(false, true)) return
            clients.remove(this)
            reconcileDragOverlays()
            for (push in activePushes.values) push.abort()
            activePushes.clear()
            transport.close()
        }

        fun runLoop() {
            val nonceBytes = ByteArray(32)
            secureRandom.nextBytes(nonceBytes)
            val nonceHex = nonceBytes.joinToString("") { "%02x".format(it) }
            try {
                transport.setSoTimeout(5_000)
                sendJson(
                    JsonObject().apply {
                        addProperty("type", "hello")
                        addProperty("protocol_version", PROTOCOL_VERSION)
                        addProperty("nonce", nonceHex)
                        addProperty("device_name", Build.MODEL ?: "Android")
                        addProperty("has_all_files", hasAllFilesAccess())
                        addProperty("has_paired_token", BridgePrefs.pairedToken(this@BridgeAgentService).isNotBlank())
                    },
                )
                val authType = input.readByte()
                val authLen = input.readInt()
                if (authType != FRAME_JSON || authLen <= 0 || authLen > 16 * 1024) {
                    sendError(0, "unauthorized", "unauthorized")
                    return
                }
                val authBuf = ByteArray(authLen)
                input.readFully(authBuf)
                val authJson = JsonParser.parseString(String(authBuf, Charsets.UTF_8)).asJsonObject
                val msgType = authJson.get("type")?.asString ?: ""
                val mode = authJson.get("mode")?.asString ?: ""
                val hmac = authJson.get("hmac")?.asString ?: ""
                if (msgType != "auth" || !verifyAuth(mode, nonceHex, hmac, allowUsbBootstrap = !transport.isTls)) {
                    Log.w(TAG, "SEC-01 auth failed mode=$mode tls=${transport.isTls}")
                    sendError(0, "unauthorized", "unauthorized")
                    return
                }
                authenticated = true
                transport.setSoTimeout(0)
                clients.add(this)
                reconcileDragOverlays()
                sendJson(JsonObject().apply { addProperty("type", "auth_ok") })
                if (BridgeService.instance?.isExternalCastActive() != true) {
                    pendingNotificationSyncAfterCast = false
                    com.androidbridge.features.NotificationHandler.ensureBoundAndSync(
                        this@BridgeAgentService,
                        initialSync = true,
                    )
                } else {
                    pendingNotificationSyncAfterCast = true
                }
                BatteryHandler.readCurrent(this@BridgeAgentService)?.let { snap ->
                    lastBatterySnap = snap
                    sendJson(
                        JsonObject().apply {
                            addProperty("type", "battery")
                            addProperty("level", snap.level)
                            addProperty("charging", snap.charging)
                            addProperty("plugged", snap.plugged)
                            addProperty("tsMs", System.currentTimeMillis())
                        },
                    )
                }

                while (!closed.get() && running) {
                    val type = input.readByte()
                    val length = input.readInt()
                    if (length < 0 || length > 16 * 1024 * 1024) {
                        throw IllegalStateException("Invalid frame length: $length")
                    }
                    when (type) {
                        FRAME_JSON -> {
                            val buf = ByteArray(length)
                            input.readFully(buf)
                            val json = JsonParser.parseString(String(buf, Charsets.UTF_8)).asJsonObject
                            handleControl(json)
                        }
                        FRAME_BINARY -> {
                            if (length < 4) throw IllegalStateException("Short binary frame")
                            val reqId = input.readInt()
                            val payloadLen = length - 4
                            if (payloadLen <= reusableReadBuf.size) {
                                input.readFully(reusableReadBuf, 0, payloadLen)
                                handlePushChunk(reqId, reusableReadBuf, payloadLen)
                            } else {
                                val buf = ByteArray(payloadLen)
                                input.readFully(buf)
                                handlePushChunk(reqId, buf, payloadLen)
                            }
                        }
                        else -> {
                            val skip = ByteArray(length)
                            input.readFully(skip)
                        }
                    }
                }
            } catch (_: EOFException) {
            } catch (t: Throwable) {
                Log.w(TAG, "client loop ended: ${t.message}")
            } finally {
                close()
            }
        }

        private fun handleControl(json: JsonObject) {
            val type = json.get("type")?.asString ?: return
            val id = try {
                val el = json.get("id")
                if (el != null && el.isJsonPrimitive && el.asJsonPrimitive.isNumber) el.asInt else 0
            } catch (_: Throwable) {
                0
            }
            when (type) {
                "hello" -> {
                    Log.i(TAG, "hello from Mac: ${json.get("device_name")?.asString}")
                }
                "list" -> serviceScope.launch { handleList(id, json) }
                "thumb" -> serviceScope.launch { handleThumb(id, json) }
                "fetch" -> serviceScope.launch { handleFetch(id, json) }
                "fetch_dir" -> serviceScope.launch { handleFetchDir(id, json) }
                "search" -> serviceScope.launch { handleSearch(id, json) }
                "push" -> handlePushStart(id, json)
                "push_done" -> handlePushFinish(id)
                "cancel" -> {
                    cancelledIds.add(id)
                    activePushes.remove(id)?.abort()
                    json.get("dragId")?.asString?.takeIf { it.isNotEmpty() }?.let {
                        releaseDragSession(it)
                    }
                }
                "ensure_overlays" -> {
                    ensureDragOverlaysWithRetries()
                    sendJson(
                        JsonObject().apply {
                            addProperty("type", "overlays_ensured")
                        },
                    )
                }
                "capture_drag_drop" -> {
                    val dragId = json.get("dragId")?.asString ?: ""
                    val displayId = json.get("displayId")?.asInt ?: Display.DEFAULT_DISPLAY
                    mainHandler.post {
                        // Never ACK before a host is actually armed on the requested display:
                        // the Mac waits for `capture_armed` and then injects the drop immediately.
                        if (!overlayHosts.containsKey(displayId)) {
                            attachOverlaysOnMainSync()
                        }
                        val dragOwnerHost = overlayHosts.values.firstOrNull { it.matchesDrag(dragId) }
                        val targetHost = overlayHosts[displayId] ?: dragOwnerHost
                        val armedOnDisplay = targetHost?.displayId ?: -1
                        if (targetHost != null) {
                            targetHost.armFullScreenCapture(dragId) { ok ->
                                sendJson(
                                    JsonObject().apply {
                                        addProperty("type", "capture_armed")
                                        addProperty("dragId", dragId)
                                        addProperty("armed", ok)
                                        addProperty("displayId", targetHost.displayId)
                                        addProperty("requestedDisplayId", displayId)
                                    },
                                )
                            }
                        } else {
                            Log.w(TAG, "capture_drag_drop: no overlay host for display=$displayId dragId=$dragId")
                            sendJson(
                                JsonObject().apply {
                                    addProperty("type", "capture_armed")
                                    addProperty("dragId", dragId)
                                    addProperty("armed", false)
                                    addProperty("displayId", armedOnDisplay)
                                    addProperty("requestedDisplayId", displayId)
                                },
                            )
                        }
                    }
                }
                "set_active_cast_display" -> {
                    val enabled = json.get("enabled")?.takeIf { !it.isJsonNull }?.asBoolean ?: true
                    val displayId = json.get("displayId")?.asInt ?: Display.DEFAULT_DISPLAY
                    val next = if (enabled && displayId >= 0) displayId else -1
                    if (next != activeCastDisplayId) {
                        activeCastDisplayId = next
                        Log.i(TAG, "active cast display set to $next (dragOut=$enabled)")
                    }
                    reconcileDragOverlays()
                }
                "release_drag" -> {
                    json.get("dragId")?.asString?.takeIf { it.isNotEmpty() }?.let {
                        releaseDragSession(it)
                    }
                }
                "set_feature" -> {
                    val name = json.get("feature")?.asString ?: ""
                    val enabled = json.get("enabled")?.takeIf { !it.isJsonNull }?.asBoolean ?: true
                    if (name == "drag_out") {
                        dragOutEnabled = enabled
                        reconcileDragOverlays()
                    } else if (name.isNotEmpty()) {
                        BridgeService.instance?.applyRemoteFeatureToggle(name, enabled)
                    }
                    sendJson(
                        JsonObject().apply {
                            addProperty("type", "feature_updated")
                            addProperty("feature", name)
                            addProperty("enabled", enabled)
                        },
                    )
                }
                "sync_notifications" -> {
                    if (BridgeService.instance?.isExternalCastActive() != true) {
                        pendingNotificationSyncAfterCast = false
                        com.androidbridge.features.NotificationHandler.ensureBoundAndSync(
                            this@BridgeAgentService,
                            initialSync = true,
                        )
                    } else {
                        pendingNotificationSyncAfterCast = true
                    }
                }
                "notif_action" -> {
                    val notifId = json.get("id")?.asString ?: ""
                    val action = json.get("action")?.asString ?: ""
                    val replyText = json.get("reply_text")?.takeIf { !it.isJsonNull }?.asString ?: ""
                    com.androidbridge.features.NotificationHandler.instance
                        ?.performAction(notifId, action, replyText)
                }
                "open_notif_settings" -> {
                    try {
                        startActivity(
                            Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                        )
                    } catch (_: Throwable) {
                    }
                }
                "pick_file_to_mac" -> {
                    val targetDisplayId = json.get("displayId")?.asInt ?: Display.DEFAULT_DISPLAY
                    mainHandler.post {
                        try {
                            val pickIntent = Intent(this@BridgeAgentService, com.androidbridge.ui.MainActivity::class.java).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                                putExtra("action", "send_file")
                            }
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && targetDisplayId > 0) {
                                val opts = android.app.ActivityOptions.makeBasic().setLaunchDisplayId(targetDisplayId)
                                startActivity(pickIntent, opts.toBundle())
                            } else {
                                startActivity(pickIntent)
                            }
                        } catch (t: Throwable) {
                            Log.w(TAG, "pick_file_to_mac failed: ${t.message}")
                        }
                    }
                }
                "resolve_file_at_point" -> serviceScope.launch {
                    val t0 = SystemClock.elapsedRealtime()
                    val normX = json.get("normX")?.asFloat ?: 0.5f
                    val normY = json.get("normY")?.asFloat ?: 0.5f
                    val dexMode = json.get("dexMode")?.asBoolean ?: false
                    val action = json.get("action")?.asString ?: "send"

                    val resolvedFiles = LinkedHashMap<String, File>()
                    var checkedCount = 0
                    if (action == "send") {
                        val snap = BridgeAccessibilityService.findCheckedSelection(dexMode)
                        checkedCount = snap.groups.size
                        if (snap.groups.isNotEmpty()) {
                            for (f in resolveLabelGroupsBatch(snap.groups)) {
                                resolvedFiles[f.canonicalPath] = f
                            }
                        }
                        // Folder enumeration does not prove the contents match a filtered selection.
                        // Never expand Select All by guessing; request the original shared URIs instead.
                        val decision = SelectionGuard.decide(
                            snap.reportedSelectionCount, checkedCount, resolvedFiles.size, snap.selectAllChecked,
                            snap.selectionHeaderPresent,
                        )
                        if (decision == SelectionGuard.Decision.PARTIAL || decision == SelectionGuard.Decision.UNKNOWN) {
                            sendJson(JsonObject().apply {
                                addProperty("type", "resolved_file_send")
                                addProperty("found", false)
                                addProperty("action", action)
                                addProperty("reason_code", if (decision == SelectionGuard.Decision.PARTIAL) "partial_selection" else "selection_unverified")
                                addProperty("resolved_count", resolvedFiles.size)
                                snap.reportedSelectionCount?.let { addProperty("selection_count", it) }
                            })
                            return@launch
                        }
                    }

                    val labels = if (resolvedFiles.isEmpty() || action != "send") {
                        BridgeAccessibilityService.findFileLabelsAtPoint(normX, normY, dexMode)
                    } else {
                        emptyList()
                    }
                    if (resolvedFiles.isEmpty()) {
                        val single = resolveLabelsToLocalFile(labels)
                        if (single != null && single.exists()) {
                            resolvedFiles[single.canonicalPath] = single
                        }
                    }
                    val elapsedMs = SystemClock.elapsedRealtime() - t0
                    Log.i(TAG, "resolve_file_at_point checkedGroups=$checkedCount resolved=${resolvedFiles.size} in ${elapsedMs}ms")

                    val fileList = resolvedFiles.values.toList()
                    if (fileList.isNotEmpty()) {
                        val first = fileList.first()
                        val parentDir = if (first.isDirectory) first.canonicalPath else (first.parentFile?.canonicalPath ?: "/sdcard")
                        val itemsArr = JsonArray()
                        for (f in fileList) {
                            itemsArr.add(
                                JsonObject().apply {
                                    addProperty("path", f.canonicalPath)
                                    addProperty("name", f.name)
                                    addProperty("size", if (f.isFile) f.length() else 0L)
                                    addProperty("isDir", f.isDirectory)
                                    addProperty("mime", guessMime(f))
                                },
                            )
                        }
                        sendJson(
                            JsonObject().apply {
                                addProperty("type", if (action == "send") "resolved_file_send" else "locate_file_result")
                                addProperty("found", true)
                                addProperty("action", action)
                                addProperty("path", first.canonicalPath)
                                addProperty("parentDir", parentDir)
                                addProperty("name", first.name)
                                addProperty("size", if (first.isFile) first.length() else 0L)
                                addProperty("isDir", first.isDirectory)
                                addProperty("mime", guessMime(first))
                                add("items", itemsArr)
                            },
                        )
                    } else {
                        sendJson(
                            JsonObject().apply {
                                addProperty("type", if (action == "send") "resolved_file_send" else "locate_file_result")
                                addProperty("found", false)
                                addProperty("action", action)
                                addProperty("reason", if (labels.isEmpty()) "No file label detected under cursor" else "Could not match '${labels.first()}' on storage")
                            },
                        )
                    }
                }
            }
        }

        /**
         * Resolves multiple selected tile label groups in ONE batched MediaStore.Files IN(...) query (~5ms total)
         * and falls back to resolveLabelsToLocalFile() only for unmatched items (e.g. non-indexed folders or truncated names).
         */
        private fun resolveLabelGroupsBatch(groups: List<List<String>>): List<File> {
            if (groups.isEmpty()) return emptyList()
            val ignored = setOf(
                "back", "search", "more options", "all", "today", "yesterday", "this week",
                "recent files", "cancel", "navigate up", "selected", "not selected",
                "checked", "unchecked", "checkbox", "select all", "internal storage", "sd card",
                "downloads", "documents", "images", "videos", "audio", "my files",
                "document", "image", "video", "folder", "file",
            )
            val sizeOrCountRegex = Regex(
                "^(\\d+(?:[.,]\\d+)?\\s*(?:b|kb|mb|gb|tb|bytes|item|items|file|files|folder|folders)|\\d{1,2}:\\d{2}\\s*(?:am|pm)?|(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\\s+\\d{1,2}(?:,?\\s*\\d{2,4})?)$",
                RegexOption.IGNORE_CASE,
            )

            val perGroupClean = groups.map { group ->
                val out = LinkedHashSet<String>()
                for (raw in group) {
                    val t = raw.trim()
                    if (t.isEmpty()) continue
                    if (t.contains(",")) {
                        val first = t.substringBefore(",").trim()
                        if (first.length >= 2 && !ignored.contains(first.lowercase()) && !sizeOrCountRegex.matches(first)) {
                            out.add(first)
                        }
                    }
                    if (t.length >= 2 && !ignored.contains(t.lowercase()) && !sizeOrCountRegex.matches(t)) {
                        out.add(t)
                    }
                }
                out.toList()
            }

            val exactNames = LinkedHashSet<String>()
            for (cands in perGroupClean) {
                for (c in cands) {
                    if (!c.contains("...") && !c.contains("…")) exactNames.add(c)
                }
            }

            val byName = HashMap<String, File>()
            if (exactNames.isNotEmpty()) {
                val filesUri = MediaStore.Files.getContentUri("external")
                val proj = arrayOf(MediaStore.Files.FileColumns.DATA, MediaStore.Files.FileColumns.DISPLAY_NAME)
                val nameList = exactNames.toList()
                // Chunk to stay well under SQLite's 999 bind parameter limit.
                for (chunk in nameList.chunked(200)) {
                    val placeholders = chunk.joinToString(",") { "?" }
                    val sel = "${MediaStore.Files.FileColumns.DISPLAY_NAME} IN ($placeholders)"
                    try {
                        contentResolver.query(
                            filesUri,
                            proj,
                            sel,
                            chunk.toTypedArray(),
                            "${MediaStore.Files.FileColumns.DATE_MODIFIED} DESC",
                        )?.use { cursor ->
                            while (cursor.moveToNext()) {
                                val dataPath = cursor.getString(0) ?: continue
                                val dispName = cursor.getString(1) ?: continue
                                val key = dispName.lowercase()
                                if (!byName.containsKey(key)) {
                                    val safe = resolveSafePath(dataPath)
                                    if (safe != null && safe.exists()) byName[key] = safe
                                }
                            }
                        }
                    } catch (_: Throwable) {
                    }
                }
            }

            val results = LinkedHashMap<String, File>()
            for (idx in groups.indices) {
                val cands = perGroupClean[idx]
                var matched: File? = null
                for (c in cands) {
                    val hit = byName[c.lowercase()]
                    if (hit != null) {
                        matched = hit
                        break
                    }
                }
                if (matched == null) {
                    matched = resolveLabelsToLocalFile(groups[idx])
                }
                if (matched != null && matched.exists()) {
                    results[matched.canonicalPath] = matched
                }
            }
            return results.values.toList()
        }

        private fun resolveLabelsToLocalFile(labels: List<String>): File? {
            if (labels.isEmpty()) return null
            val ignored = setOf(
                "back", "search", "more options", "all", "today", "yesterday", "this week",
                "recent files", "cancel", "navigate up", "selected", "not selected",
                "checked", "unchecked", "checkbox", "select all", "internal storage", "sd card",
                "downloads", "documents", "images", "videos", "audio", "my files",
                "document", "image", "video", "folder", "file",
            )
            val extRegex = Regex(".*\\.[A-Za-z0-9]{2,5}$")
            val sizeOrCountRegex = Regex(
                "^(\\d+(?:[.,]\\d+)?\\s*(?:b|kb|mb|gb|tb|bytes|item|items|file|files|folder|folders)|\\d{1,2}:\\d{2}\\s*(?:am|pm)?|(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)\\s+\\d{1,2}(?:,?\\s*\\d{2,4})?)$",
                RegexOption.IGNORE_CASE,
            )

            // Expand Samsung One UI composite labels like "FolderName, 3 items, Selected"
            // into their leading clean name while stripping UI/metadata noise.
            val rawExpanded = LinkedHashSet<String>()
            for (raw in labels) {
                val trimmed = raw.trim()
                if (trimmed.isEmpty()) continue
                if (trimmed.contains(",")) {
                    val firstSeg = trimmed.substringBefore(",").trim()
                    if (firstSeg.isNotEmpty()) rawExpanded.add(firstSeg)
                }
                rawExpanded.add(trimmed)
            }

            val candidates = rawExpanded
                .filter { s ->
                    val lower = s.lowercase()
                    s.length >= 2 && !ignored.contains(lower) && !sizeOrCountRegex.matches(s)
                }
                .sortedByDescending { label ->
                    when {
                        extRegex.matches(label) && !label.contains("...") && !label.contains("…") -> 4
                        extRegex.matches(label) -> 3
                        !label.contains(",") && !label.contains("...") && !label.contains("…") -> 2
                        label.contains("...") || label.contains("…") -> 1
                        else -> 0
                    }
                }
            if (candidates.isEmpty()) return null

            // Fast path 1 (~2ms indexed SQLite lookup): MediaStore.Files for all photos, docs, videos, and indexed folders.
            val filesUri = MediaStore.Files.getContentUri("external")
            val proj = arrayOf(MediaStore.Files.FileColumns.DATA, MediaStore.Files.FileColumns.DISPLAY_NAME)

            for (raw in candidates) {
                val normalized = raw.replace("…", "...")
                val (selection, arg) = if (normalized.contains("...")) {
                    val parts = normalized.split("...")
                    val prefix = parts.firstOrNull()?.trim().orEmpty()
                    val suffix = parts.lastOrNull()?.trim().orEmpty()
                    if (prefix.length + suffix.length < 3) continue
                    "${MediaStore.Files.FileColumns.DISPLAY_NAME} LIKE ?" to "$prefix%$suffix"
                } else {
                    "${MediaStore.Files.FileColumns.DISPLAY_NAME} = ?" to normalized
                }
                try {
                    contentResolver.query(
                        filesUri,
                        proj,
                        selection,
                        arrayOf(arg),
                        "${MediaStore.Files.FileColumns.DATE_MODIFIED} DESC",
                    )?.use { cursor ->
                        while (cursor.moveToNext()) {
                            val dataPath = cursor.getString(0) ?: continue
                            val safe = resolveSafePath(dataPath)
                            if (safe != null && safe.exists()) return safe
                        }
                    }
                } catch (_: Throwable) {
                }
            }

            // Fast path 2 (<1ms O(1) stat checks): direct existence check for non-indexed folders & files.
            val primary = Environment.getExternalStorageDirectory() ?: return null
            val commonDirs = listOf(
                primary,
                File(primary, "Download"),
                File(primary, "Documents"),
                File(primary, "Pictures"),
                File(primary, "DCIM"),
                File(primary, "Movies"),
            ).filter { it.exists() && it.isDirectory }

            for (raw in candidates) {
                val normalized = raw.replace("…", "...")
                if (!normalized.contains("...") && !normalized.contains("/")) {
                    for (dir in commonDirs) {
                        val direct = File(dir, normalized)
                        if (direct.exists()) {
                            val safe = resolveSafePath(direct.canonicalPath)
                            if (safe != null && safe.exists()) return safe
                        }
                    }
                }
            }

            // Fast path 3 (shallow 1-level scan only — never recurses into DCIM/Camera): catches case-insensitive or truncated folder names.
            for (raw in candidates) {
                val normalized = raw.replace("…", "...")
                val isTruncated = normalized.contains("...")
                val prefix = if (isTruncated) normalized.substringBefore("...").trim().lowercase() else ""
                val suffix = if (isTruncated) normalized.substringAfterLast("...").trim().lowercase() else ""
                val exactLower = normalized.lowercase()
                for (dir in commonDirs) {
                    val match = dir.listFiles()
                        ?.filter { f ->
                            val n = f.name
                            !n.startsWith(".") && n != "Android" && if (isTruncated) {
                                prefix.length + suffix.length >= 3 && n.lowercase().startsWith(prefix) && n.lowercase().endsWith(suffix)
                            } else {
                                n.lowercase() == exactLower
                            }
                        }
                        ?.maxByOrNull { it.lastModified() }
                    if (match != null) {
                        val safe = resolveSafePath(match.canonicalPath)
                        if (safe != null && safe.exists()) return safe
                    }
                }
            }
            return null
        }

        private fun handleList(id: Int, json: JsonObject) {
            val reqPath = json.get("path")?.asString ?: "/sdcard"
            val offset = (json.get("offset")?.asInt ?: 0).coerceAtLeast(0)
            val limit = (json.get("limit")?.asInt ?: MAX_LIST_LIMIT).coerceIn(1, MAX_LIST_LIMIT)

            val dir = resolveSafePath(reqPath)
            if (dir == null || !dir.exists() || !dir.isDirectory) {
                sendError(id, "not_found", "Directory not accessible: $reqPath")
                return
            }

            val allFiles = (dir.listFiles() ?: emptyArray())
                .filter { !it.name.startsWith(".") }
                .sortedWith(compareBy<File>({ !it.isDirectory }, { it.name.lowercase() }))

            val slice = allFiles.drop(offset).take(limit)
            val items = JsonArray()
            for (f in slice) {
                items.add(
                    JsonObject().apply {
                        addProperty("name", f.name)
                        addProperty("path", f.canonicalPath)
                        addProperty("isDir", f.isDirectory)
                        addProperty("size", if (f.isFile) f.length() else 0L)
                        addProperty("mtime", f.lastModified())
                        addProperty("mime", guessMime(f))
                    },
                )
            }

            val rootsArr = JsonArray()
            for ((label, rootFile) in allowedStorageRoots()) {
                rootsArr.add(
                    JsonObject().apply {
                        addProperty("label", label)
                        addProperty("path", rootFile.canonicalPath)
                    },
                )
            }

            sendJson(
                JsonObject().apply {
                    addProperty("type", "list_result")
                    addProperty("id", id)
                    addProperty("path", dir.canonicalPath)
                    addProperty("total", allFiles.size)
                    addProperty("hasMore", offset + slice.size < allFiles.size)
                    add("items", items)
                    add("roots", rootsArr)
                },
            )
        }

        private fun handleThumb(id: Int, json: JsonObject) {
            val reqPath = json.get("path")?.asString ?: ""
            val reqSize = (json.get("size")?.asInt ?: 160).coerceIn(48, 512)
            val file = resolveSafePath(reqPath)
            if (file == null || !file.exists() || !file.isFile) {
                sendError(id, "not_found", "Thumbnail target missing")
                return
            }
            val mime = guessMime(file)
            val bitmap: Bitmap? = try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    if (mime.startsWith("video/")) {
                        ThumbnailUtils.createVideoThumbnail(file, Size(reqSize, reqSize), null)
                    } else if (mime.startsWith("image/")) {
                        ThumbnailUtils.createImageThumbnail(file, Size(reqSize, reqSize), null)
                    } else {
                        null
                    }
                } else {
                    @Suppress("DEPRECATION")
                    if (mime.startsWith("video/")) {
                        ThumbnailUtils.createVideoThumbnail(file.path, MediaStore.Images.Thumbnails.MINI_KIND)
                    } else {
                        null
                    }
                }
            } catch (_: Throwable) {
                null
            }

            if (bitmap == null) {
                sendError(id, "no_thumb", "No thumbnail for ${file.name}")
                return
            }

            val baos = ByteArrayOutputStream()
            bitmap.compress(Bitmap.CompressFormat.JPEG, 78, baos)
            bitmap.recycle()
            val bytes = baos.toByteArray()

            sendJson(
                JsonObject().apply {
                    addProperty("type", "thumb_meta")
                    addProperty("id", id)
                    addProperty("size", bytes.size)
                },
            )
            sendBinaryChunk(id, bytes, bytes.size)
            sendJson(
                JsonObject().apply {
                    addProperty("type", "thumb_done")
                    addProperty("id", id)
                },
            )
        }

        private fun handleFetch(id: Int, json: JsonObject) {
            cancelledIds.remove(id)
            val offset = (json.get("offset")?.asLong ?: 0L).coerceAtLeast(0L)
            val sourceEl = json.get("source") ?: run {
                sendError(id, "bad_request", "Missing source")
                return
            }

            if (sourceEl.isJsonPrimitive) {
                val file = resolveSafePath(sourceEl.asString)
                if (file == null || !file.exists() || !file.isFile) {
                    sendError(id, "not_found", "File not found")
                    return
                }
                sendJson(
                    JsonObject().apply {
                        addProperty("type", "fetch_meta")
                        addProperty("id", id)
                        addProperty("size", file.length())
                        addProperty("name", file.name)
                        addProperty("isDir", false)
                    },
                )
                try {
                    FileInputStream(file).use { fis ->
                        if (offset > 0) skipFully(fis, offset)
                        streamInput(id, fis)
                    }
                    if (!cancelledIds.remove(id)) {
                        sendJson(JsonObject().apply { addProperty("type", "fetch_done"); addProperty("id", id) })
                    }
                } catch (t: Throwable) {
                    sendError(id, "io_error", t.message ?: "Read failed")
                }
                return
            }

            // Drag session URI source: {dragId, index}
            if (sourceEl.isJsonObject) {
                val obj = sourceEl.asJsonObject
                val dragId = obj.get("dragId")?.asString ?: ""
                val index = obj.get("index")?.asInt ?: -1
                val session = dragSessions[dragId]
                val item = session?.items?.firstOrNull { it.index == index }
                if (item == null) {
                    sendError(id, "drag_expired", "Drag item no longer available")
                    return
                }
                sendJson(
                    JsonObject().apply {
                        addProperty("type", "fetch_meta")
                        addProperty("id", id)
                        addProperty("size", item.size)
                        addProperty("name", item.name)
                        addProperty("isDir", item.isDir)
                    },
                )
                try {
                    val directFile = item.localPath?.let { File(it) }?.takeIf { it.exists() && it.isFile }
                    val stream: InputStream? = if (directFile != null) {
                        FileInputStream(directFile)
                    } else {
                        contentResolver.openInputStream(item.uri)
                    }
                    if (stream == null) {
                        sendError(id, "uri_unreadable", "Cannot open URI for ${item.name}")
                        return
                    }
                    stream.use { ins ->
                        if (offset > 0) skipFully(ins, offset)
                        streamInput(id, ins)
                    }
                    if (!cancelledIds.remove(id)) {
                        sendJson(JsonObject().apply { addProperty("type", "fetch_done"); addProperty("id", id) })
                    }
                } catch (t: Throwable) {
                    sendError(id, "io_error", t.message ?: "URI stream failed")
                }
            }
        }

        private fun handleFetchDir(id: Int, json: JsonObject) {
            cancelledIds.remove(id)
            val sourceEl = json.get("source") ?: run {
                sendError(id, "bad_request", "Missing source")
                return
            }

            if (sourceEl.isJsonPrimitive) {
                val rootDir = resolveSafePath(sourceEl.asString)
                if (rootDir == null || !rootDir.exists() || !rootDir.isDirectory) {
                    sendError(id, "not_found", "Folder not found")
                    return
                }
                sendJson(
                    JsonObject().apply {
                        addProperty("type", "fetch_meta")
                        addProperty("id", id)
                        addProperty("size", 0L)
                        addProperty("name", rootDir.name)
                        addProperty("isDir", true)
                    },
                )
                try {
                    val basePath = rootDir.canonicalPath
                    fun walk(dir: File, depth: Int) {
                        if (depth > MAX_WALK_DEPTH || cancelledIds.contains(id) || closed.get()) return
                        val children = dir.listFiles() ?: return
                        for (child in children) {
                            if (cancelledIds.contains(id) || closed.get()) return
                            if (child.name.startsWith(".")) continue
                            if (Files.isSymbolicLink(child.toPath())) continue
                            val rel = child.canonicalPath.removePrefix("$basePath/")
                            if (child.isDirectory) {
                                sendJson(
                                    JsonObject().apply {
                                        addProperty("type", "dir_entry")
                                        addProperty("id", id)
                                        addProperty("relPath", rel)
                                        addProperty("size", 0L)
                                        addProperty("isDir", true)
                                    },
                                )
                                walk(child, depth + 1)
                            } else if (child.isFile) {
                                sendJson(
                                    JsonObject().apply {
                                        addProperty("type", "dir_entry")
                                        addProperty("id", id)
                                        addProperty("relPath", rel)
                                        addProperty("size", child.length())
                                        addProperty("isDir", false)
                                    },
                                )
                                FileInputStream(child).use { fis ->
                                    streamInput(id, fis)
                                }
                            }
                        }
                    }
                    walk(rootDir, 0)
                    if (!cancelledIds.remove(id)) {
                        sendJson(JsonObject().apply { addProperty("type", "fetch_done"); addProperty("id", id) })
                    }
                } catch (t: Throwable) {
                    sendError(id, "io_error", t.message ?: "Folder stream failed")
                }
                return
            }

            // Drag session directory URI (DocumentsContract tree URI)
            if (sourceEl.isJsonObject) {
                val obj = sourceEl.asJsonObject
                val dragId = obj.get("dragId")?.asString ?: ""
                val index = obj.get("index")?.asInt ?: -1
                val item = dragSessions[dragId]?.items?.firstOrNull { it.index == index }
                if (item == null) {
                    sendError(id, "drag_expired", "Drag folder no longer available")
                    return
                }
                sendJson(
                    JsonObject().apply {
                        addProperty("type", "fetch_meta")
                        addProperty("id", id)
                        addProperty("size", 0L)
                        addProperty("name", item.name)
                        addProperty("isDir", true)
                    },
                )
                try {
                    val directDir = item.localPath?.let { File(it) }?.takeIf { it.exists() && it.isDirectory }
                    if (directDir != null) {
                        val basePath = directDir.canonicalPath
                        fun walkLocal(dir: File, depth: Int) {
                            if (depth > MAX_WALK_DEPTH || cancelledIds.contains(id) || closed.get()) return
                            for (child in dir.listFiles().orEmpty()) {
                                if (cancelledIds.contains(id) || closed.get()) return
                                if (child.name.startsWith(".")) continue
                                if (Files.isSymbolicLink(child.toPath())) continue
                                val rel = child.canonicalPath.removePrefix("$basePath/")
                                if (child.isDirectory) {
                                    sendJson(JsonObject().apply { addProperty("type", "dir_entry"); addProperty("id", id); addProperty("relPath", rel); addProperty("size", 0L); addProperty("isDir", true) })
                                    walkLocal(child, depth + 1)
                                } else if (child.isFile) {
                                    sendJson(JsonObject().apply { addProperty("type", "dir_entry"); addProperty("id", id); addProperty("relPath", rel); addProperty("size", child.length()); addProperty("isDir", false) })
                                    FileInputStream(child).use { fis -> streamInput(id, fis) }
                                }
                            }
                        }
                        walkLocal(directDir, 0)
                    } else {
                        streamDocumentTree(id, item.uri, "")
                    }
                    if (!cancelledIds.remove(id)) {
                        sendJson(JsonObject().apply { addProperty("type", "fetch_done"); addProperty("id", id) })
                    }
                } catch (t: Throwable) {
                    sendError(id, "io_error", t.message ?: "Tree URI stream failed")
                }
            }
        }

        private fun streamDocumentTree(id: Int, treeUri: Uri, prefix: String) {
            val docId = try {
                DocumentsContract.getDocumentId(treeUri)
            } catch (_: Throwable) {
                DocumentsContract.getTreeDocumentId(treeUri)
            }
            val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, docId)
            val cols = arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE,
                DocumentsContract.Document.COLUMN_SIZE,
            )
            contentResolver.query(childrenUri, cols, null, null, null)?.use { cursor ->
                while (cursor.moveToNext()) {
                    if (cancelledIds.contains(id) || closed.get()) return
                    val childId = cursor.getString(0) ?: continue
                    val name = cursor.getString(1) ?: continue
                    val mime = cursor.getString(2) ?: ""
                    val size = cursor.getLong(3)
                    val rel = if (prefix.isEmpty()) name else "$prefix/$name"
                    val childUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, childId)
                    val isDir = mime == DocumentsContract.Document.MIME_TYPE_DIR
                    sendJson(
                        JsonObject().apply {
                            addProperty("type", "dir_entry")
                            addProperty("id", id)
                            addProperty("relPath", rel)
                            addProperty("size", if (isDir) 0L else size)
                            addProperty("isDir", isDir)
                        },
                    )
                    if (isDir) {
                        streamDocumentTree(id, childUri, rel)
                    } else {
                        contentResolver.openInputStream(childUri)?.use { ins ->
                            streamInput(id, ins)
                        }
                    }
                }
            }
        }

        private fun handleSearch(id: Int, json: JsonObject) {
            cancelledIds.remove(id)
            val query = (json.get("query")?.asString ?: "").trim().lowercase()
            val rootPath = json.get("root")?.asString ?: "/sdcard"
            if (query.isEmpty()) {
                sendJson(JsonObject().apply { addProperty("type", "search_done"); addProperty("id", id) })
                return
            }
            val rootDir = resolveSafePath(rootPath)
            if (rootDir == null || !rootDir.exists()) {
                sendError(id, "not_found", "Search root not found")
                return
            }

            val batch = JsonArray()
            var totalSent = 0
            fun flushBatch() {
                if (batch.size() == 0) return
                val copy = JsonArray()
                for (el in batch) copy.add(el)
                while (batch.size() > 0) batch.remove(0)
                sendJson(
                    JsonObject().apply {
                        addProperty("type", "search_result")
                        addProperty("id", id)
                        add("items", copy)
                    },
                )
            }

            fun walk(dir: File, depth: Int) {
                if (cancelledIds.contains(id) || closed.get() || totalSent >= 500 || depth > 6) return
                val children = dir.listFiles() ?: return
                for (f in children) {
                    if (cancelledIds.contains(id) || closed.get() || totalSent >= 500) return
                    val n = f.name
                    if (n.startsWith(".") || n == "Android") continue
                    if (n.lowercase().contains(query)) {
                        batch.add(
                            JsonObject().apply {
                                addProperty("name", n)
                                addProperty("path", f.canonicalPath)
                                addProperty("isDir", f.isDirectory)
                                addProperty("size", if (f.isFile) f.length() else 0L)
                                addProperty("mtime", f.lastModified())
                                addProperty("mime", guessMime(f))
                            },
                        )
                        totalSent++
                        if (batch.size() >= 25) flushBatch()
                    }
                    if (f.isDirectory) walk(f, depth + 1)
                }
            }
            walk(rootDir, 0)
            flushBatch()
            if (!cancelledIds.remove(id)) {
                sendJson(JsonObject().apply { addProperty("type", "search_done"); addProperty("id", id) })
            }
        }

        private fun handlePushStart(id: Int, json: JsonObject) {
            val destRaw = json.get("destPath")?.asString ?: ""
            if (destRaw.contains('\u0000')) {
                sendError(id, "forbidden", "Invalid destination path")
                return
            }
            val leaf = File(destRaw).name
            if (leaf.isBlank() || leaf == "." || leaf == ".." || leaf.contains('/') || leaf.contains('\\')) {
                sendError(id, "forbidden", "Invalid filename")
                return
            }
            val safeDest = resolveSafePath(destRaw)
            if (safeDest == null) {
                sendError(id, "forbidden", "Invalid destination path")
                return
            }
            try {
                safeDest.parentFile?.mkdirs()
                val tmp = File(safeDest.parentFile, ".ab_push_${id}_${System.currentTimeMillis()}.part")
                val fos = FileOutputStream(tmp)
                activePushes[id] = PushState(safeDest, tmp, fos)
            } catch (t: Throwable) {
                sendError(id, "io_error", t.message ?: "Cannot create file")
            }
        }

        private fun handlePushChunk(reqId: Int, data: ByteArray, length: Int) {
            val push = activePushes[reqId] ?: return
            try {
                push.fos.write(data, 0, length)
            } catch (t: Throwable) {
                activePushes.remove(reqId)?.abort()
                sendError(reqId, "io_error", t.message ?: "Write failed")
            }
        }

        private fun handlePushFinish(id: Int) {
            val push = activePushes.remove(id) ?: return
            try {
                push.fos.flush()
                push.fos.close()
                if (push.dest.exists()) push.dest.delete()
                if (!push.tmp.renameTo(push.dest)) {
                    push.tmp.copyTo(push.dest, overwrite = true)
                    push.tmp.delete()
                }
                MediaScannerConnection.scanFile(
                    this@BridgeAgentService,
                    arrayOf(push.dest.canonicalPath),
                    null,
                    null,
                )
                sendJson(
                    JsonObject().apply {
                        addProperty("type", "push_done")
                        addProperty("id", id)
                        addProperty("path", push.dest.canonicalPath)
                    },
                )
            } catch (t: Throwable) {
                push.abort()
                sendError(id, "io_error", t.message ?: "Finalize push failed")
            }
        }

        private fun streamInput(id: Int, ins: InputStream) {
            val buf = ByteArray(CHUNK_SIZE)
            while (!cancelledIds.contains(id) && !closed.get()) {
                val read = ins.read(buf)
                if (read <= 0) break
                sendBinaryChunk(id, buf, read)
            }
        }

        private fun skipFully(ins: InputStream, bytesToSkip: Long) {
            var remaining = bytesToSkip
            while (remaining > 0) {
                val skipped = ins.skip(remaining)
                if (skipped <= 0) {
                    if (ins.read() < 0) break
                    remaining -= 1
                } else {
                    remaining -= skipped
                }
            }
        }
    }

    private class PushState(
        val dest: File,
        val tmp: File,
        val fos: FileOutputStream,
    ) {
        fun abort() {
            try {
                fos.close()
            } catch (_: Throwable) {
            }
            try {
                tmp.delete()
            } catch (_: Throwable) {
            }
        }
    }

    private fun hasAllFilesAccess(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) Environment.isExternalStorageManager() else true

    // ------------------------------------------------------------- Notification

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val mgr = getSystemService(NotificationManager::class.java) ?: return
        val ch = NotificationChannel(CHANNEL_ID, "AndroidBridge Agent", NotificationManager.IMPORTANCE_MIN).apply {
            setShowBadge(false)
            setSound(null, null)
        }
        mgr.createNotificationChannel(ch)
    }

    private fun startForegroundNotification() {
        val notif = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_bridge)
            .setContentTitle("AndroidBridge connected")
            .setContentText("Connected to Mac")
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        } else {
            startForeground(NOTIFICATION_ID, notif)
        }
    }
}
