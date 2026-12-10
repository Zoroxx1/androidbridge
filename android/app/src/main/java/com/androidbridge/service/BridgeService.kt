package com.androidbridge.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.hardware.display.DisplayManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import com.androidbridge.R
import com.androidbridge.features.BatteryHandler
import com.androidbridge.features.CallHandler
import com.androidbridge.features.CastPacer
import com.androidbridge.features.CameraStreamHandler
import com.androidbridge.features.ClipboardHandler
import com.androidbridge.features.ContactsHandler
import com.androidbridge.features.FileTransferHandler
import com.androidbridge.features.HandoffHandler
import com.androidbridge.features.NotificationHandler
import com.androidbridge.features.ScreenMirrorHandler
import com.androidbridge.features.SmsHandler
import com.androidbridge.shared.BridgePrefs
import com.androidbridge.shared.Feature
import com.androidbridge.shared.Packet
import com.androidbridge.ui.MainActivity
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import java.security.SecureRandom

/**
 * Foreground service owning the TLS socket, discovery lanes, contacts/call-log sync,
 * 60-second idle low-power mode, rich persistent notification with quick actions,
 * and every feature handler.
 */
class BridgeService : Service() {

    companion object {
        private const val TAG = "AndroidBridge/service"
        private const val CHANNEL_ID = "bridge_status"
        private const val NOTIFICATION_ID = 4711
    const val ACTION_START_MIRROR = "com.androidbridge.ACTION_START_MIRROR"
    const val ACTION_STOP_WEBCAM = "com.androidbridge.ACTION_STOP_WEBCAM"
    const val ACTION_SYNC_CLIPBOARD = "com.androidbridge.ACTION_SYNC_CLIPBOARD"
    const val ACTION_CONNECT = "com.androidbridge.ACTION_CONNECT"
    const val ACTION_DISCONNECT = "com.androidbridge.ACTION_DISCONNECT"
    const val ACTION_OPEN_APP = "com.androidbridge.ACTION_OPEN_APP"

        private const val CONTACTS_RESYNC_MS = 5 * 60_000L
        private const val IDLE_TIMEOUT_MS = 60_000L

        @Volatile
        var instance: BridgeService? = null

        fun start(context: Context) {
            val intent = Intent(context, BridgeService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, BridgeService::class.java))
        }

        fun newPairingCode(context: Context): String {
            val code = "%06d".format(SecureRandom().nextInt(1_000_000))
            BridgePrefs.publishPairingCode(context.applicationContext, code)
            return code
        }
    }

    interface StatusListener {
        fun onStatusChanged(connected: Boolean, detail: String)
    }

    @Volatile
    var statusListener: StatusListener? = null

    @Volatile
    private var connected: Boolean = false

    @Volatile
    private var statusDetail: String = "Searching..."

    @Volatile
    private var lowPowerMode: Boolean = false

    @Volatile
    private var externalCastActive: Boolean = false

    @Volatile
    private var wsCastStateActive: Boolean = false

    @Volatile
    private var pendingContactsResyncAfterCast: Boolean = false

    @Volatile
    private var pendingLinkSyncAfterCast: Boolean = false

    private val castStateLock = Any()
    private var externalCastWakeLock: PowerManager.WakeLock? = null
    private var externalCastWifiLock: WifiManager.WifiLock? = null

    @Volatile
    private var lastTrafficAt: Long = System.currentTimeMillis()

    private var scrcpyDisplayListener: DisplayManager.DisplayListener? = null
    private val scrcpyDisplayIds = mutableSetOf<Int>()
    /** Pairs of (NetworkCallback, ConnectivityManager) for cleanup on destroy. */
    private val networkCallbacks = mutableListOf<Pair<ConnectivityManager.NetworkCallback, ConnectivityManager>>()

    private val castWsDisconnectGraceTask = Runnable {
        wsCastStateActive = false
        if (!hasActiveScrcpyDisplay()) {
            updateExternalCastActive(false, "ws_disconnect_grace_expired")
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private lateinit var mdns: MdnsManager
    private lateinit var connection: ConnectionManager
    private val castPacer by lazy { CastPacer(connection) }
    private lateinit var webRtc: WebRtcManager
    private lateinit var sms: SmsHandler
    private lateinit var calls: CallHandler
    private lateinit var clipboard: ClipboardHandler
    private lateinit var files: FileTransferHandler
    private lateinit var mirror: ScreenMirrorHandler
    private lateinit var handoff: HandoffHandler
    private lateinit var contacts: ContactsHandler
    private lateinit var webcam: CameraStreamHandler
    private lateinit var battery: BatteryHandler
    @OptIn(ExperimentalCoroutinesApi::class)
    private val fileScope = CoroutineScope(SupervisorJob() + Dispatchers.IO.limitedParallelism(1))

    @Volatile
    private var lastProgressNotifyAt = 0L

    private val contactsResyncTask = object : Runnable {
        override fun run() {
            if (!connected) return
            if (externalCastActive) {
                // Defer periodic contacts resync until 60s after external scrcpy cast ends.
                pendingContactsResyncAfterCast = true
                return
            }
            contacts.syncAll()
            mainHandler.postDelayed(this, CONTACTS_RESYNC_MS)
        }
    }

    private val idleCheckTask = Runnable {
        val idleMs = System.currentTimeMillis() - lastTrafficAt
        if (externalCastActive) {
            // Keep mDNS and radios quiet during active scrcpy cast (no unregister/register churn).
            armIdleTimer(IDLE_TIMEOUT_MS)
            return@Runnable
        }
        if (!lowPowerMode && idleMs >= IDLE_TIMEOUT_MS) {
            enterLowPowerMode()
        } else if (!lowPowerMode) {
            armIdleTimer((IDLE_TIMEOUT_MS - idleMs).coerceAtLeast(1_000L))
        }
    }

    private fun armIdleTimer(delayMs: Long = IDLE_TIMEOUT_MS) {
        mainHandler.removeCallbacks(idleCheckTask)
        mainHandler.postDelayed(idleCheckTask, delayMs)
    }

    private val mirrorActionReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            when (intent?.action) {
                ACTION_START_MIRROR -> {
                    wakeFromIdle()
                    if (webcam.isRunning()) webcam.stop()
                    connection.sendPacket(Packet.build(Packet.TYPE to Packet.MIRROR_START))
                    mirror.handleMirrorStart()
                }
                ACTION_STOP_WEBCAM -> {
                    webcam.stop()
                    notifyStatus()
                }
                ACTION_SYNC_CLIPBOARD -> {
                    // One-tap clipboard sync from the persistent notification.
                    wakeFromIdle()
                    if (feature(Feature.CLIPBOARD)) clipboard.syncFromForeground()
                    recordActivity("Clipboard synced (notification)")
                    notifyStatus()
                }
                ACTION_CONNECT -> {
                    wakeFromIdle()
                    if (!connected) {
                        connection.reconnect()
                    }
                    recordActivity("Connect tapped (notification)")
                    notifyStatus()
                }
                ACTION_DISCONNECT -> {
                    wakeFromIdle()
                    if (connected) {
                        connection.dropActive()
                    }
                    recordActivity("Disconnect tapped (notification)")
                    notifyStatus()
                }
                ACTION_OPEN_APP -> {
                    val openIntent = Intent(this, MainActivity::class.java)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                    startActivity(openIntent)
                    recordActivity("Open app tapped (notification)")
                }
            }
        }
    }

    fun isConnected(): Boolean = connected
    fun isExternalCastActive(): Boolean = externalCastActive
    fun statusText(): String = statusDetail
    fun isScreenMirrorRunning(): Boolean = mirror.isRunning()
    fun isWebcamRunning(): Boolean = webcam.isRunning()

    /** Called by BridgeAccessibilityService when a copy event is detected — updates the
     *  persistent notification to show "📋 Copied — syncing…" so the user knows it's
     *  being handled automatically. */
    fun notifyClipboardCopied() {
        recordActivity("Clipboard copy detected — syncing…")
        notifyStatus()
    }

    fun startWebcam() {
        wakeFromIdle()
        if (mirror.isRunning()) {
            connection.sendPacket(Packet.build(Packet.TYPE to Packet.WEBCAM_ERROR, "reason" to "mirror_active"))
            return
        }
        webcam.start()
    }
    fun stopWebcam() {
        webcam.stop()
    }

    fun formattedLastActivity(): String {
        val label = BridgePrefs.lastActivityText(this)
        val at = BridgePrefs.lastActivityTime(this)
        if (label.isEmpty() || at == 0L) return ""
        val elapsedMin = ((System.currentTimeMillis() - at) / 60_000L).coerceAtLeast(0L)
        val ago = when {
            elapsedMin < 1L -> "just now"
            elapsedMin == 1L -> "1 min ago"
            elapsedMin < 60L -> "$elapsedMin min ago"
            else -> "${elapsedMin / 60L}h ago"
        }
        return "$label · $ago"
    }

    fun recordActivity(label: String) {
        lastTrafficAt = System.currentTimeMillis()
        armIdleTimer()
        BridgePrefs.storeLastActivity(this, label, lastTrafficAt)
        notifyStatus()
    }

    fun refreshNotification() {
        notifyStatus()
    }

    fun wakeFromIdle() {
        lastTrafficAt = System.currentTimeMillis()
        armIdleTimer()
        if (!lowPowerMode) return
        lowPowerMode = false
        mdns.registerService()
        mirror.resumeFromLowPower()
        Log.i(TAG, "woke from low-power mode")
    }

    private fun enterLowPowerMode() {
        if (externalCastActive) return
        lowPowerMode = true
        mdns.unregisterService()
        if (mirror.isRunning()) {
            mirror.pauseForLowPower()
        }
        Log.i(TAG, "entered low-power mode after 60s idle")
    }

    private fun scanScrcpyDisplayIds(): Set<Int> {
        return try {
            val dm = getSystemService(DisplayManager::class.java) ?: return emptySet()
            val ids = mutableSetOf<Int>()
            for (d in dm.displays) {
                if (d.name?.contains("scrcpy", ignoreCase = true) == true) ids.add(d.displayId)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val allDisplays = dm.getDisplays("android.hardware.display.category.ALL_INCLUDING_DISABLED")
                if (allDisplays != null) {
                    for (d in allDisplays) {
                        if (d.name?.contains("scrcpy", ignoreCase = true) == true) ids.add(d.displayId)
                    }
                }
            }
            ids
        } catch (_: Throwable) {
            emptySet()
        }
    }

    private fun hasActiveScrcpyDisplay(): Boolean = scanScrcpyDisplayIds().isNotEmpty()

    private fun updateExternalCastActive(active: Boolean, source: String) {
        val prev: Boolean
        synchronized(castStateLock) {
            prev = externalCastActive
            externalCastActive = active
        }
        if (active) {
            if (mirror.isRunning()) {
                mirror.stop()
            }
            if (!prev) {
                webRtc.stop()
                acquireExternalCastLocks()
                Log.i(TAG, "external cast isolation ENABLED ($source)")
            }
        } else if (prev) {
            releaseExternalCastLocks()
            Log.i(TAG, "external cast isolation RELEASED ($source)")
            val hadPendingLinkSync = pendingLinkSyncAfterCast
            val hadAgentPendingSync = BridgeAgentService.instance?.consumePendingNotificationSync() == true
            if (hadPendingLinkSync || hadAgentPendingSync) {
                pendingLinkSyncAfterCast = false
                NotificationHandler.ensureBoundAndSync(this, initialSync = true)
            }
            if (connected) {
                webRtc.start()
                if (hadPendingLinkSync) {
                    if (feature(Feature.SMS)) sms.loadHistory()
                }
                if (pendingContactsResyncAfterCast) {
                    pendingContactsResyncAfterCast = false
                    mainHandler.removeCallbacks(contactsResyncTask)
                    mainHandler.postDelayed(contactsResyncTask, 60_000L)
                }
            }
        }
    }

    private fun acquireExternalCastLocks() {
        try {
            if (externalCastWakeLock == null) {
                val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                val wl = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "AndroidBridge:ExternalCast")
                wl?.setReferenceCounted(false)
                externalCastWakeLock = wl
            }
            externalCastWakeLock?.takeIf { !it.isHeld }?.acquire(6L * 60L * 60L * 1000L)
        } catch (t: Throwable) {
            Log.w(TAG, "acquireExternalCastLocks wakeLock failed: ${t.message}")
        }
        try {
            if (externalCastWifiLock == null) {
                val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    @Suppress("DEPRECATION")
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                val wifiLock = wm?.createWifiLock(mode, "AndroidBridge:ExternalCastWifi")
                wifiLock?.setReferenceCounted(false)
                externalCastWifiLock = wifiLock
            }
            externalCastWifiLock?.takeIf { !it.isHeld }?.acquire()
        } catch (t: Throwable) {
            Log.w(TAG, "acquireExternalCastLocks wifiLock failed: ${t.message}")
        }
    }

    private fun releaseExternalCastLocks() {
        try {
            externalCastWakeLock?.takeIf { it.isHeld }?.release()
        } catch (_: Throwable) {
        }
        try {
            externalCastWifiLock?.takeIf { it.isHeld }?.release()
        } catch (_: Throwable) {
        }
    }

    private fun registerScrcpyDisplayWatcher() {
        val dm = getSystemService(DisplayManager::class.java) ?: return
        val listener = object : DisplayManager.DisplayListener {
            override fun onDisplayAdded(displayId: Int) {
                val ids = scanScrcpyDisplayIds()
                synchronized(castStateLock) { scrcpyDisplayIds.addAll(ids) }
                if (ids.isNotEmpty()) updateExternalCastActive(true, "display_added:$displayId")
            }
            override fun onDisplayRemoved(displayId: Int) {
                val ids = scanScrcpyDisplayIds()
                val removedKnownScrcpy = synchronized(castStateLock) {
                    val removed = scrcpyDisplayIds.remove(displayId)
                    scrcpyDisplayIds.retainAll(ids)
                    removed
                }
                if (ids.isEmpty()) {
                    if (removedKnownScrcpy) {
                        wsCastStateActive = false
                        mainHandler.removeCallbacks(castWsDisconnectGraceTask)
                    }
                    if (!wsCastStateActive || removedKnownScrcpy) {
                        updateExternalCastActive(false, "display_removed:$displayId")
                    }
                }
            }
            override fun onDisplayChanged(displayId: Int) {
                // No-op on VRR refresh changes
            }
        }
        scrcpyDisplayListener = listener
        dm.registerDisplayListener(listener, mainHandler)
        val initialIds = scanScrcpyDisplayIds()
        synchronized(castStateLock) {
            scrcpyDisplayIds.clear()
            scrcpyDisplayIds.addAll(initialIds)
        }
        if (initialIds.isNotEmpty()) updateExternalCastActive(true, "initial_display_scan")
    }

    private fun unregisterScrcpyDisplayWatcher() {
        val listener = scrcpyDisplayListener ?: return
        scrcpyDisplayListener = null
        try {
            getSystemService(DisplayManager::class.java)?.unregisterDisplayListener(listener)
        } catch (_: Throwable) {
        }
    }

    fun syncClipboardIfNeeded() {
        if (feature(Feature.CLIPBOARD)) clipboard.syncFromForeground()
    }

    /** Called by ClipboardIME when the clipboard changes in the background (IMEs are exempt
     * from Android 10–17's ClipboardService focus restriction). */
    fun clipboardSyncFromIME(text: String) {
        if (!feature(Feature.CLIPBOARD)) return
        // Clear the loop-back mark — this is a legitimate user copy, not an echo.
        clearClipboardLoopBack()
        clipboard.onBackgroundClip(text)
        recordActivity("Clipboard synced (IME)")
    }

    /** Marks text as outgoing (phone → Mac) so ClipboardSyncActivity can detect
     *  Mac→Phone→Mac loop-backs and skip them. */
    fun markClipboardSentToMac(text: String) {
        lastSentToMacText = text
        lastSentToMacAt = System.currentTimeMillis()
    }

    /** Returns true if `text` matches what we just sent to Mac (within 2 seconds),
     *  indicating a Mac→Phone→Mac loop-back that should be skipped. */
    fun isClipboardLoopBack(text: String): Boolean {
        if (lastSentToMacText == null || lastSentToMacAt == 0L) return false
        if (System.currentTimeMillis() - lastSentToMacAt > 2_000L) return false
        return lastSentToMacText == text
    }

    /** Clears the loop-back mark. Called after a successful phone→Mac send. */
    fun clearClipboardLoopBack() {
        lastSentToMacText = null
        lastSentToMacAt = 0L
    }

    /** Last text sent FROM phone TO Mac — used to break Mac→Phone→Mac loops. */
    @Volatile
    private var lastSentToMacText: String? = null
    @Volatile
    private var lastSentToMacAt = 0L

    fun packetSink(): Packet.Sink = connection

    // ------------------------------------------------------------- lifecycle

    override fun onCreate() {
        super.onCreate()
        instance = this
        createChannel()

        mdns = MdnsManager(this)

        // Re-register mDNS and bind TLS server socket on Wi-Fi/Hotspot connectivity so the Mac
        // can re-discover the phone immediately after a network transition (spec §2.2).
        val connectivityManager = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        val networkCallback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                val caps = cm?.getNetworkCapabilities(network) ?: return
                // Only re-advertise on non-cellular networks (Wi-Fi / Ethernet / Hotspot).
                if (caps.hasTransport(ConnectivityManager.TRANSPORT_WIFI) ||
                    caps.hasTransport(ConnectivityManager.TRANSPORT_ETHERNET)) {
                    mdns.registerService()
                    connection.start()
                    Log.i(TAG, "network available — re-registered mDNS + TLS socket")
                }
            }

            override fun onLost(network: Network) {
                Log.i(TAG, "network lost")
            }
        }
        connectivityManager?.registerDefaultNetworkCallback(networkCallback)
        networkCallbacks.add(networkCallback to connectivityManager)

        connection = ConnectionManager(
            context = this,
            onPacket = { json ->
                wakeFromIdle()
                route(json)
            },
            onBinary = { bytes ->
                wakeFromIdle()
                if (calls.isAudioActive) calls.handleBinary(bytes) else files.handleBinary(bytes)
            },
            onLinkUp = { description -> onLinkUp(description) },
            onLinkDown = { onLinkDown() },
            onPaired = {
                if (externalCastActive) {
                    pendingContactsResyncAfterCast = true
                } else {
                    contacts.syncAll()
                }
                notifyStatus()
            },
        )

        webRtc = WebRtcManager(
            context = this,
            sendSignaling = { json -> connection.sendPacket(json) },
            onLinkUp = { description -> onLinkUp(description) },
            onFrame = { bytes, binary ->
                wakeFromIdle()
                if (binary) {
                    if (calls.isAudioActive) calls.handleBinary(bytes) else files.handleBinary(bytes)
                } else {
                    routeJson(bytes)
                }
            },
        )

        sms = SmsHandler(this, connection) { feature(Feature.SMS) }
        calls = CallHandler(this, connection, { feature(Feature.CALLS) }) {
            mainHandler.postDelayed({ if (connected) contacts.syncAll() }, 1_500L)
        }
        clipboard = ClipboardHandler(this, connection) { feature(Feature.CLIPBOARD) }
        files = FileTransferHandler(this, connection, { feature(Feature.FILES) }) { name, done, total ->
            publishTransferProgress(name, done, total)
        }
        mirror = ScreenMirrorHandler(
            context = this,
            sink = connection,
            enabled = { feature(Feature.SCREEN_MIRROR) },
            onStopped = {
                BridgeAgentService.instance?.reconcileDragOverlays()
                notifyStatus()
            },
            onRequestCapturePermission = {
                val intent = Intent(this, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                    .putExtra(MainActivity.EXTRA_REQUEST_MIRROR, true)
                startActivity(intent)
            },
            onSendDraggedFile = { file ->
                fileScope.launch {
                    files.sendLocalFile(file, destination = "desktop")
                }
            },
        )
        handoff = HandoffHandler(this, connection)
        contacts = ContactsHandler(this, connection)
        webcam = CameraStreamHandler(this, connection, { feature(Feature.WEBCAM) }) { active, _, _ ->
            notifyStatus()
            if (active) recordActivity("Webcam active")
        }
        battery = BatteryHandler(this, connection) { snap ->
            BridgeAgentService.instance?.broadcastBatterySnapshot(snap)
        }

        val mirrorFilter = IntentFilter().apply {
            addAction(ACTION_START_MIRROR)
            addAction(ACTION_STOP_WEBCAM)
            addAction(ACTION_SYNC_CLIPBOARD)
            addAction(ACTION_CONNECT)
            addAction(ACTION_DISCONNECT)
            addAction(ACTION_OPEN_APP)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(mirrorActionReceiver, mirrorFilter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            registerReceiver(mirrorActionReceiver, mirrorFilter)
        }
        registerScrcpyDisplayWatcher()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startInForeground()

        if (!BridgePrefs.hasPaired(this) && BridgePrefs.currentPairingCode(this).isEmpty()) {
            Log.i(TAG, "pairing code ${newPairingCode(this)}")
        }

        mdns.registerService()
        connection.start()
        webRtc.start()
        handoff.register()
        battery.register()
        applyFeatureState()
        bindNotificationSink()

        armIdleTimer()

        notifyStatus()
        return START_STICKY
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        mirror.onConfigurationChanged(newConfig)
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        castPacer.stop()
        releaseExternalCastLocks()
        unregisterScrcpyDisplayWatcher()
        mainHandler.removeCallbacks(castWsDisconnectGraceTask)
        mainHandler.removeCallbacks(contactsResyncTask)
        mainHandler.removeCallbacks(idleCheckTask)
        try {
            unregisterReceiver(mirrorActionReceiver)
        } catch (_: Throwable) {
        }
        webcam.stop()
        mirror.stop()
        battery.unregister()
        handoff.unregister()
        clipboard.unregister()
        sms.unregister()
        calls.unregister()
        connection.stop()
        webRtc.stop()
        // Unregister network change callbacks (spec §2.2).
        for ((callback, cm) in networkCallbacks) {
            cm.unregisterNetworkCallback(callback)
        }
        networkCallbacks.clear()
        mdns.unregisterService()
        fileScope.cancel()

        NotificationHandler.instance?.let { it.sink = null }
        instance = null
        statusListener = null
        super.onDestroy()
        Log.i(TAG, "destroyed")
    }

    // ------------------------------------------------------------ discovery

    private fun onLinkUp(description: String) {
        connected = true
        statusDetail = description
        mainHandler.removeCallbacks(castWsDisconnectGraceTask)
        wakeFromIdle()
        notifyStatus()
        statusListener?.onStatusChanged(true, description)
        battery.sendCurrent(force = true)
        bindNotificationSink()
        if (externalCastActive) {
            pendingContactsResyncAfterCast = true
            pendingLinkSyncAfterCast = true
            if (wsCastStateActive && !hasActiveScrcpyDisplay()) {
                // Reconcile quickly if Mac reconnects after stopping Mirror while WS was down
                // and did not send CAST_STATE(false) before or right on handshake.
                mainHandler.postDelayed(castWsDisconnectGraceTask, 5_000L)
            }
        } else {
            webRtc.start()
            NotificationHandler.ensureBoundAndSync(this, initialSync = true)
            if (feature(Feature.SMS)) sms.loadHistory()
            contacts.syncAll()
            mainHandler.removeCallbacks(contactsResyncTask)
            mainHandler.postDelayed(contactsResyncTask, CONTACTS_RESYNC_MS)
        }
    }

    private fun onLinkDown() {
        connected = false
        statusDetail = "Searching..."
        mainHandler.removeCallbacks(contactsResyncTask)
        mainHandler.removeCallbacks(castWsDisconnectGraceTask)
        if ((externalCastActive || wsCastStateActive) && !hasActiveScrcpyDisplay()) {
            mainHandler.postDelayed(castWsDisconnectGraceTask, 30_000L)
        } else if (!hasActiveScrcpyDisplay() && !wsCastStateActive) {
            updateExternalCastActive(false, "link_down")
        }
        notifyStatus()
        statusListener?.onStatusChanged(false, statusDetail)
    }

    private fun notifyStatus() {
        val manager = getSystemService(NotificationManager::class.java) ?: return
        manager.notify(NOTIFICATION_ID, buildNotification())
        statusListener?.onStatusChanged(connected, statusDetail)
    }

    private fun bindNotificationSink() {
        NotificationHandler.instance?.let { it.sink = connection }
    }

    fun rebindNotifications() {
        bindNotificationSink()
    }

    fun sendRawJson(rawJson: String) {
        if (connected) {
            connection.sendPacket(rawJson)
        }
    }

    private fun publishTransferProgress(name: String, done: Long, total: Long) {
        lastTrafficAt = System.currentTimeMillis()
        val now = System.currentTimeMillis()
        if (total > 0 && done < total && now - lastProgressNotifyAt < 300L) return
        lastProgressNotifyAt = now
        if (total > 0 && done >= total) {
            recordActivity("File: $name")
        }
    }

    // --------------------------------------------------------------- routing

    private fun route(json: com.google.gson.JsonObject) {
        val type = Packet.type(json)
        when (type) {
            "rtc_offer", "rtc_answer", "rtc_candidate" -> webRtc.handleSignaling(json)

            Packet.SMS, Packet.SEND_SMS, Packet.SYNC_SMS -> {
                if (feature(Feature.SMS)) {
                    sms.handlePacket(json)
                    val target = Packet.string(json, "to").ifEmpty { Packet.string(json, "from") }
                    if (target.isNotEmpty()) recordActivity("Last SMS: $target")
                }
            }

            "sync_contacts" -> contacts.syncAll()

            Packet.INCOMING_CALL, Packet.CALL_ACTION, Packet.DIAL_OUT,
            Packet.AUDIO_START, Packet.AUDIO_STOP -> {
                if (feature(Feature.CALLS)) {
                    calls.handlePacket(json)
                    if (type == Packet.DIAL_OUT) {
                        recordActivity("Call: ${Packet.string(json, "number")}")
                    }
                }
            }

            Packet.NOTIFICATION, Packet.NOTIF_ACTION, Packet.NOTIF_REMOVED,
            Packet.SYNC_NOTIFICATIONS -> {
                if (type == Packet.SYNC_NOTIFICATIONS) {
                    if (externalCastActive) {
                        pendingLinkSyncAfterCast = true
                    } else {
                        NotificationHandler.ensureBoundAndSync(this, initialSync = true)
                    }
                } else if (NotificationHandler.isMirroringEnabled(this)) {
                    NotificationHandler.instance?.handlePacket(json)
                }
            }

            Packet.OPEN_NOTIF_SETTINGS -> {
                try {
                    startActivity(
                        Intent(android.provider.Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                    )
                } catch (_: Throwable) {
                }
            }

            Packet.CLIPBOARD -> {
                if (feature(Feature.CLIPBOARD) && !externalCastActive) {
                    clipboard.handlePacket(json)
                    recordActivity("Clipboard synced")
                }
            }

            Packet.FILE_START, Packet.FILE_END, Packet.FILE_REQUEST ->
                if (feature(Feature.FILES)) files.handlePacket(json)

            Packet.DRAG_FILE_BOX -> mirror.handlePacket(json)

            Packet.INPUT, Packet.MIRROR_CONTROL, Packet.MIRROR_START,
            Packet.DEX_HINT, Packet.DEX_TOGGLE, Packet.DRAG_FILE_REQUEST -> {
                if (type == Packet.MIRROR_START && webcam.isRunning()) {
                    webcam.stop()
                }
                if (feature(Feature.SCREEN_MIRROR)) mirror.handlePacket(json)
            }

            Packet.WEBCAM_START -> {
                if (mirror.isRunning()) {
                    mirror.stop()
                }
                webcam.start()
            }

            Packet.WEBCAM_STOP, Packet.WEBCAM_SELECT, Packet.WEBCAM_QUALITY,
            Packet.WEBCAM_MIC, Packet.WEBCAM_TORCH, Packet.WEBCAM_ZOOM ->
                webcam.handlePacket(json)

            Packet.MAC_STATUS -> {
                val name = Packet.string(json, "mac_name")
                if (name.isNotEmpty()) BridgePrefs.storePairedMacName(this, name)
            }

            Packet.HANDOFF, "handoff_to_android" -> {
                handoff.handlePacket(json)
                recordActivity("Handoff opened")
            }

            Packet.SET_FEATURE -> {
                val name = Packet.string(json, "feature")
                val enabled = json.get("enabled")?.takeIf { !it.isJsonNull }?.asBoolean ?: true
                applyRemoteFeatureToggle(name, enabled)
            }

            Packet.CAST_STATE -> {
                val active = json.get("active")?.takeIf { !it.isJsonNull }?.asBoolean ?: false
                val dex = json.get("dex")?.takeIf { !it.isJsonNull }?.asBoolean ?: false
                val isWireless = json.get("isWireless")?.takeIf { !it.isJsonNull }?.asBoolean ?: false
                val pacerEnabled = json.get("pacerEnabled")?.takeIf { !it.isJsonNull }?.asBoolean ?: false
                mainHandler.removeCallbacks(castWsDisconnectGraceTask)
                wsCastStateActive = active
                castPacer.setCastActive(active, isWireless, pacerEnabled)
                updateExternalCastActive(active || hasActiveScrcpyDisplay(), "ws_cast_state:dex=$dex")
            }

            Packet.PICK_FILE_TO_MAC -> {
                val dexMode = json.get("dexMode")?.takeIf { !it.isJsonNull }?.asBoolean ?: false
                launchFilePickerToMac(dexMode)
            }
        }
    }

    private fun launchFilePickerToMac(dexMode: Boolean) {
        mainHandler.post {
            try {
                val pickIntent = Intent(this, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                    putExtra("action", "send_file")
                }
                val targetDisplayId = if (dexMode) {
                    val dm = getSystemService(DisplayManager::class.java)
                    dm?.displays?.firstOrNull { d ->
                        d.displayId != android.view.Display.DEFAULT_DISPLAY &&
                            (d.name?.contains("scrcpy", ignoreCase = true) == true)
                    }?.displayId ?: android.view.Display.DEFAULT_DISPLAY
                } else {
                    android.view.Display.DEFAULT_DISPLAY
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && targetDisplayId != android.view.Display.DEFAULT_DISPLAY) {
                    val opts = android.app.ActivityOptions.makeBasic().setLaunchDisplayId(targetDisplayId)
                    startActivity(pickIntent, opts.toBundle())
                } else {
                    startActivity(pickIntent)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "launchFilePickerToMac failed: ${t.message}")
            }
        }
    }

    fun applyRemoteFeatureToggle(name: String, enabled: Boolean) {
        val target = Feature.values().firstOrNull { it.prefKey == name } ?: return
        BridgePrefs.setFeatureEnabled(this, target, enabled)
        mainHandler.post {
            if (!enabled) {
                if (target == Feature.SCREEN_MIRROR && mirror.isRunning()) mirror.stop()
                if (target == Feature.WEBCAM && webcam.isRunning()) webcam.stop()
            }
            applyFeatureState()
            notifyStatus()
        }
        Log.i(TAG, "live feature toggle: $name=$enabled")
    }

    private fun routeJson(bytes: ByteArray) {
        val json = Packet.parse(String(bytes, Charsets.UTF_8)) ?: return
        route(json)
    }

    // ------------------------------------------------------------- features

    private fun feature(target: Feature): Boolean =
        BridgePrefs.featureEnabled(this, target)

    fun applyFeatureState() {
        if (feature(Feature.SMS)) sms.register() else sms.unregister()
        if (feature(Feature.CALLS)) {
            calls.register()
            if (connected) contacts.syncAll()
        } else {
            calls.unregister()
        }
        if (feature(Feature.CLIPBOARD)) clipboard.register() else clipboard.unregister()
        bindNotificationSink()
    }

    fun startScreenMirror(resultCode: Int, data: Intent) {
        wakeFromIdle()
        if (webcam.isRunning()) webcam.stop()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val type = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                try {
                    startForeground(
                        NOTIFICATION_ID,
                        buildNotification(),
                        type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION,
                    )
                } catch (t: Throwable) {
                    Log.w(TAG, "projection type upgrade failed: ${t.message}")
                }
            } else {
                @Suppress("DEPRECATION")
                startForeground(
                    NOTIFICATION_ID,
                    buildNotification(),
                    type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION,
                )
            }
        }
        mirror.start(resultCode, data)
        BridgeAgentService.instance?.reconcileDragOverlays()
    }

    fun sendFile(uri: Uri, displayName: String, size: Long) {
        wakeFromIdle()
        fileScope.launch {
            files.sendFile(uri, displayName, size)
        }
    }

    fun sendFiles(uris: List<Uri>) {
        wakeFromIdle()
        fileScope.launch {
            for (uri in uris) {
                files.sendFile(uri)
            }
        }
    }

    fun sendHandoff(url: String, title: String = "") {
        wakeFromIdle()
        handoff.sendHandoff(url, title)
        recordActivity("Handoff sent")
    }

    fun stopScreenMirror() {
        mirror.stop()
        notifyStatus()
    }

    fun unpair() {
        BridgePrefs.clearPairing(this)
        connection.dropActive()
        newPairingCode(this)
        connected = false
        statusDetail = "Searching..."
        notifyStatus()
    }

    // --------------------------------------------------------------- plumbing

    private fun startInForeground() {
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        val channel = NotificationChannel(
            CHANNEL_ID,
            getString(R.string.notification_channel_name),
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            setShowBadge(false)
            setSound(null, null)
        }
        manager.createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val macName = BridgePrefs.pairedMacName(this).ifEmpty { "MacBook" }
        val title = if (connected) {
            "AndroidBridge • Connected to $macName"
        } else {
            "AndroidBridge • Searching..."
        }
        val activity = formattedLastActivity()
        val text = when {
            webcam.isRunning() -> "📷 Webcam active · ${webcam.activeResolution()} · ${webcam.activeFps()}fps"
            connected -> if (activity.isNotEmpty()) "Last activity: $activity" else statusDetail
            else -> "Looking for paired Mac on local network"
        }

        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_bridge)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(openIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)

        if (BridgePrefs.showQuickActionsInNotification(this)) {
            // --- Connect / Disconnect ---
            val connectIntent = PendingIntent.getBroadcast(
                this, 10, Intent(ACTION_CONNECT).setPackage(packageName),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val disconnectIntent = PendingIntent.getBroadcast(
                this, 11, Intent(ACTION_DISCONNECT).setPackage(packageName),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

            // --- Send File ---
            val sendFileIntent = PendingIntent.getActivity(
                this, 1,
                Intent(this, MainActivity::class.java)
                    .putExtra("action", "send_file")
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

            // --- Mirror / Webcam toggle ---
            val mirrorIntent = PendingIntent.getBroadcast(
                this, 2,
                Intent(if (webcam.isRunning()) ACTION_STOP_WEBCAM else ACTION_START_MIRROR).setPackage(packageName),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

            // --- Sync Clipboard (notification tap) ---
            val syncClipboardIntent = PendingIntent.getBroadcast(
                this, 3, Intent(ACTION_SYNC_CLIPBOARD).setPackage(packageName),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

            // --- Open App ---
            val openAppIntent = PendingIntent.getBroadcast(
                this, 12, Intent(ACTION_OPEN_APP).setPackage(packageName),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

            @Suppress("DEPRECATION")
            builder.addAction(0, if (connected) "🔌 Disconnect" else "🔗 Connect",
                if (connected) disconnectIntent else connectIntent)
            @Suppress("DEPRECATION")
            builder.addAction(0, "📁 Send File", sendFileIntent)
            @Suppress("DEPRECATION")
            builder.addAction(0,
                if (webcam.isRunning()) "📷 Stop Webcam" else "📱 Mirror", mirrorIntent)
            @Suppress("DEPRECATION")
            builder.addAction(0, "📋 Sync Clipboard", syncClipboardIntent)
            @Suppress("DEPRECATION")
            builder.addAction(0, "⚙ Open App", openAppIntent)
        }

        return builder.build()
    }
}
