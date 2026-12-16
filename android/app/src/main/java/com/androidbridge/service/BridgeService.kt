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
import android.net.LinkProperties
import android.net.Network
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
        const val ACTION_RECONNECT = "com.androidbridge.ACTION_RECONNECT"
        const val ACTION_CONNECT = "com.androidbridge.ACTION_CONNECT"
        const val ACTION_DISCONNECT = "com.androidbridge.ACTION_DISCONNECT"
        const val ACTION_OPEN_APP = "com.androidbridge.ACTION_OPEN_APP"
        const val ACTION_SYNC_CLIPBOARD = "com.androidbridge.ACTION_SYNC_CLIPBOARD"

        private const val CLIPBOARD_LOOPBACK_WINDOW_MS = 2_000L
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
                ACTION_RECONNECT -> {
                    restartBridgeTransport("notification")
                }
                ACTION_CONNECT -> {
                    wakeFromIdle()
                    restartBridgeTransport("notification-connect")
                    recordActivity("Connect tapped (notification)")
                    notifyStatus()
                }
                ACTION_DISCONNECT -> {
                    wakeFromIdle()
                    connection.dropActive()
                    connected = false
                    statusDetail = "Disconnected"
                    recordActivity("Disconnect tapped (notification)")
                    notifyStatus()
                }
                ACTION_OPEN_APP -> {
                    val openIntent = Intent(this@BridgeService, MainActivity::class.java)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                    startActivity(openIntent)
                }
                ACTION_SYNC_CLIPBOARD -> {
                    wakeFromIdle()
                    if (feature(Feature.CLIPBOARD)) {
                        val pi = PendingIntent.getActivity(
                            this@BridgeService,
                            42,
                            Intent(this@BridgeService, com.androidbridge.ui.ClipboardSyncActivity::class.java)
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_NO_ANIMATION),
                            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                        )
                        try {
                            pi.send()
                        } catch (t: PendingIntent.CanceledException) {
                            Log.w(TAG, "ClipboardSyncActivity pending intent cancelled: ${t.message}")
                        }
                    }
                    recordActivity("Clipboard sync requested (notification)")
                    notifyStatus()
                }
            }
        }
    }

    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    private fun registerNetworkWatcher() {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                mainHandler.post { restartBridgeTransport("net-available") }
            }
            override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                mainHandler.post {
                    if (!externalCastActive) {
                        mdns.reregisterService()
                    }
                }
            }
            override fun onLost(network: Network) {
                mainHandler.post { pauseTransport("net-lost") }
            }
        }
        networkCallback = cb
        try {
            cm.registerDefaultNetworkCallback(cb)
        } catch (t: Throwable) {
            Log.w(TAG, "registerDefaultNetworkCallback failed: ${t.message}")
            networkCallback = null
        }
    }

    private fun unregisterNetworkWatcher() {
        val cb = networkCallback ?: return
        networkCallback = null
        try {
            getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(cb)
        } catch (_: Throwable) {
            Log.w(TAG, "unregisterNetworkWatcher failed")
        }
    }

    private fun hasActiveLanInterface(): Boolean {
        return try {
            val ifaces = java.net.NetworkInterface.getNetworkInterfaces() ?: return false
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                if (!iface.isUp || iface.isLoopback) continue
                val n = iface.name?.lowercase().orEmpty()
                if (n.startsWith("wlan") || n.startsWith("swlan") || n.startsWith("ap") ||
                    n.startsWith("softap") || n.startsWith("eth") || n.startsWith("rndis")
                ) {
                    val addrs = iface.inetAddresses
                    while (addrs.hasMoreElements()) {
                        val a = addrs.nextElement()
                        if (a is java.net.Inet4Address && !a.isLoopbackAddress && a.isSiteLocalAddress) {
                            return true
                        }
                    }
                }
            }
            false
        } catch (_: Throwable) {
            false
        }
    }

    fun restartBridgeTransport(reason: String) {
        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
        val wakeLock = try {
            pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "AndroidBridge:Reconnect")?.apply {
                setReferenceCounted(false)
                acquire(15_000L)
            }
        } catch (_: Throwable) {
            null
        }
        try {
            Log.i(TAG, "restartBridgeTransport(reason=$reason)")
            lowPowerMode = false
            lastTrafficAt = System.currentTimeMillis()
            armIdleTimer()
            if (!connection.isListening()) {
                connection.start()
            }
            if (!externalCastActive) {
                mdns.reregisterService()
                webRtc.start()
            }
            statusDetail = if (connected) statusDetail else "Searching..."
            notifyStatus()
        } finally {
            try {
                wakeLock?.takeIf { it.isHeld }?.release()
            } catch (_: Throwable) {
                Log.w(TAG, "wakeLock release failed")
            }
        }
    }

    private fun pauseTransport(reason: String) {
        // Hotspot Safeguard: do not pause local transport when Hotspot (swlan0/ap0) is up.
        if (connected || externalCastActive || hasActiveLanInterface()) {
            Log.d(TAG, "pauseTransport($reason) ignored while LAN/cast active")
            return
        }
        Log.i(TAG, "pauseTransport(reason=$reason) — pausing retries while offline")
        webRtc.stop()
        mdns.unregisterService()
        statusDetail = "Waiting for network..."
        notifyStatus()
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
            Log.w(TAG, "externalCastWakeLock release failed")
        }
        try {
            externalCastWifiLock?.takeIf { it.isHeld }?.release()
        } catch (_: Throwable) {
            Log.w(TAG, "externalCastWifiLock release failed")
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
            Log.w(TAG, "unregisterScrcpyDisplayWatcher failed")
        }
    }

    @Volatile
    private var lastOutgoingClipText: String = ""

    @Volatile
    private var lastOutgoingClipAt: Long = 0L

    fun syncClipboardIfNeeded() {
        if (feature(Feature.CLIPBOARD)) clipboard.syncFromForeground()
    }

    fun clipboardSyncFromIME(text: String) {
        if (text.isEmpty() || !feature(Feature.CLIPBOARD)) return
        clearClipboardLoopBack()
        clipboard.onBackgroundClip(text)
        markClipboardSentToMac(text)
        recordActivity("Clipboard synced")
    }

    fun markClipboardSentToMac(text: String) {
        lastOutgoingClipText = text
        lastOutgoingClipAt = System.currentTimeMillis()
    }

    fun isClipboardLoopBack(text: String): Boolean {
        if (text.isEmpty() || lastOutgoingClipText.isEmpty()) return false
        val elapsed = System.currentTimeMillis() - lastOutgoingClipAt
        return elapsed in 0..CLIPBOARD_LOOPBACK_WINDOW_MS && text == lastOutgoingClipText
    }

    fun clearClipboardLoopBack() {
        lastOutgoingClipText = ""
        lastOutgoingClipAt = 0L
    }

    fun packetSink(): Packet.Sink = connection

    // ------------------------------------------------------------- lifecycle

    override fun onCreate() {
        super.onCreate()
        instance = this
        createChannel()

        mdns = MdnsManager(this)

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
            addAction(ACTION_RECONNECT)
            addAction(ACTION_CONNECT)
            addAction(ACTION_DISCONNECT)
            addAction(ACTION_OPEN_APP)
            addAction(ACTION_SYNC_CLIPBOARD)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(mirrorActionReceiver, mirrorFilter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            registerReceiver(mirrorActionReceiver, mirrorFilter)
        }
        registerScrcpyDisplayWatcher()
        registerNetworkWatcher()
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
        unregisterNetworkWatcher()
        unregisterScrcpyDisplayWatcher()
        mainHandler.removeCallbacks(castWsDisconnectGraceTask)
        mainHandler.removeCallbacks(contactsResyncTask)
        mainHandler.removeCallbacks(idleCheckTask)
        try {
            unregisterReceiver(mirrorActionReceiver)
        } catch (_: Throwable) {
            Log.w(TAG, "unregisterReceiver mirrorActionReceiver failed")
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

    fun onDialerNotificationPosted(key: String, ongoing: Boolean, hasChronometer: Boolean) {
        if (feature(Feature.CALLS)) {
            calls.onDialerNotificationPosted(key, ongoing, hasChronometer)
        }
    }

    fun onDialerNotificationRemoved(key: String) {
        if (feature(Feature.CALLS)) {
            calls.onDialerNotificationRemoved(key)
        }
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

            Packet.SMS, Packet.SEND_SMS, Packet.SYNC_SMS,
            Packet.SYNC_SMS_THREAD, Packet.SMS_MARK_READ -> {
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
                    Log.w(TAG, "open notification listener settings failed")
                }
            }

            Packet.CLIPBOARD -> {
                if (feature(Feature.CLIPBOARD) && !externalCastActive) {
                    val incomingText = Packet.string(json, "content")
                    if (incomingText.isNotEmpty() && !incomingText.startsWith("base64:")) {
                        markClipboardSentToMac(incomingText)
                    }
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
                val displayId = json.get("display_id")?.takeIf { !it.isJsonNull }?.asInt ?: -1
                mainHandler.removeCallbacks(castWsDisconnectGraceTask)
                wsCastStateActive = active
                castPacer.setCastActive(active, isWireless, pacerEnabled)
                BridgeAgentService.instance?.setActiveCastDisplay(if (active) displayId else -1)
                updateExternalCastActive(active || hasActiveScrcpyDisplay(), "ws_cast_state:dex=$dex")
            }

            Packet.PICK_FILE_TO_MAC -> {
                val dexMode = json.get("dexMode")?.takeIf { !it.isJsonNull }?.asBoolean ?: false
                launchFilePickerToMac(dexMode)
            }

            Packet.UNPAIR -> unpair()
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
            // Android/One UI caps notification quick actions at 3 visible buttons:
            // Connect/Disconnect, Sync Clipboard, and Mirror/Webcam.
            val connectDisconnectAction = if (connected) ACTION_DISCONNECT else ACTION_CONNECT
            val connectDisconnectIntent = PendingIntent.getBroadcast(
                this,
                10,
                Intent(connectDisconnectAction).setPackage(packageName),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val syncClipboardIntent = PendingIntent.getBroadcast(
                this,
                11,
                Intent(ACTION_SYNC_CLIPBOARD).setPackage(packageName),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val mirrorIntent = PendingIntent.getBroadcast(
                this,
                2,
                Intent(if (webcam.isRunning()) ACTION_STOP_WEBCAM else ACTION_START_MIRROR).setPackage(packageName),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

            val addQuickAction: (String, PendingIntent) -> Unit = { label, pi ->
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    builder.addAction(Notification.Action.Builder(null, label, pi).build())
                } else {
                    @Suppress("DEPRECATION")
                    builder.addAction(0, label, pi)
                }
            }

            addQuickAction(
                if (connected) "🔌 Disconnect" else "🔗 Connect",
                connectDisconnectIntent,
            )
            addQuickAction("📋 Sync Clipboard", syncClipboardIntent)
            addQuickAction(
                if (webcam.isRunning()) "📷 Stop Webcam" else "📱 Mirror",
                mirrorIntent,
            )
        }

        return builder.build()
    }
}
