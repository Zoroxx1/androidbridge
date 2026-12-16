package com.androidbridge.service

import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.androidbridge.shared.BridgePrefs
import com.androidbridge.shared.Packet
import com.androidbridge.security.DeviceIdentity
import com.google.gson.JsonArray
import com.google.gson.JsonObject
import org.java_websocket.WebSocket
import org.java_websocket.handshake.ClientHandshake
import org.java_websocket.server.DefaultSSLWebSocketServerFactory
import org.java_websocket.server.WebSocketServer
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.security.SecureRandom
import java.util.Collections
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLContext

/**
 * The single encrypted WebSocket endpoint: TLS on port 8765, presenting this
 * device's own certificate (see [DeviceIdentity] — no key material ships with the app).
 *
 * Handshake, in order:
 *   1. TLS is negotiated first. The Mac either pins this certificate's SHA-256
 *      fingerprint from a previous pairing, or accepts it once during first pairing
 *      and pins it immediately afterwards.
 *   2. Within five seconds the Mac must send either
 *        {"type":"pair","code":"481920"}   first run only, the code on the phone
 *        {"type":"auth","token":"<hex>"}   every run after that
 *      Anything else — or silence — closes the socket.
 *   3. Only then are feature packets routed onward.
 *
 * There is no server in the middle and no hardcoded address: the Mac finds this
 * socket through mDNS or through the STUN-discovered WebRTC lane.
 */
class ConnectionManager(
    context: Context,
    private val onPacket: (JsonObject) -> Unit,
    private val onBinary: (ByteArray) -> Unit,
    private val onLinkUp: (String) -> Unit,
    private val onLinkDown: () -> Unit,
    private val onPaired: () -> Unit,
) : Packet.Sink {

    companion object {
        const val PORT = MdnsManager.PORT
        const val ACTION_CONNECTION_STATE_CHANGED = "com.androidbridge.CONNECTION_STATE_CHANGED"
        private const val TAG = "AndroidBridge/link"
        private const val AUTH_TIMEOUT_MS = 5_000L
        private const val MAX_QUEUED_FRAMES = 256
    }

    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val random = SecureRandom()

    /** Authenticated peer socket, or null. Only ever one Mac at a time. */
    @Volatile
    private var active: WebSocket? = null

    private val authenticated = AtomicBoolean(false)

    @Volatile private var keepAliveRx = 0L
    private val keepAliveLock = Any()
    private var keepAliveTokens = 32.0
    private var keepAliveRefillMs = 0L
    private var keepAliveWindowStartMs = 0L
    private var keepAliveWindowCount = 0

    private fun resetKeepAliveState() {
        keepAliveRx = 0L
        synchronized(keepAliveLock) {
            keepAliveTokens = 32.0
            keepAliveRefillMs = 0L
            keepAliveWindowStartMs = 0L
            keepAliveWindowCount = 0
        }
    }

    /** Frames produced before the Mac authenticated; flushed as soon as it does. */
    private val pendingText = Collections.synchronizedList(mutableListOf<String>())
    private val pendingBinary = Collections.synchronizedList(mutableListOf<ByteArray>())

    @Volatile
    private var handshakeStartedAt = 0L

    private var server: WebSocketServer? = null

    // ------------------------------------------------------------------ lifecycle

    /** Binds the TLS server. Safe to call twice; the second call is a no-op. */
    fun start() {
        if (server != null) return
        val sslContext: SSLContext? = DeviceIdentity.sslContext(appContext)
        if (sslContext == null) {
            // Without TLS there is no link: the spec forbids cleartext transport.
            Log.e(TAG, "TLS context unavailable — refusing to listen in cleartext")
            return
        }

        val webSocketServer = object : WebSocketServer(InetSocketAddress(PORT)) {
            override fun onOpen(conn: WebSocket, handshake: ClientHandshake) {
                handleOpen(conn)
            }

            override fun onClose(conn: WebSocket, code: Int, reason: String, remote: Boolean) {
                handleClose(conn)
            }

            override fun onMessage(conn: WebSocket, message: String) {
                handleMessage(conn, message)
            }

            /** Binary frames are file chunks — 64 KB at a time, no JSON wrapper. */
            override fun onMessage(conn: WebSocket, message: java.nio.ByteBuffer) {
                if (!authenticated.get() || active !== conn) return
                val bytes = ByteArray(message.remaining())
                message.get(bytes)
                mainHandler.post { onBinary(bytes) }
            }

            override fun onError(conn: WebSocket?, ex: Exception) {
                // Never surfaced to the user — Rule 1: no error dialogs, ever.
                Log.w(TAG, "server error: ${ex.message}")
                if (conn != null && conn === active) {
                    handleClose(conn)
                }
            }

            override fun onStart() {
                Log.i(TAG, "listening on $PORT with TLS")
            }
        }
        webSocketServer.isReuseAddr = true
        webSocketServer.setWebSocketFactory(DefaultSSLWebSocketServerFactory(sslContext))
        server = webSocketServer
        webSocketServer.start()
    }

    /** Stops listening and drops the peer. Idempotent. */
    fun stop() {
        val current = server ?: return
        server = null
        authenticated.set(false)
        active = null
        resetKeepAliveState()
        pendingText.clear()
        pendingBinary.clear()
        try {
            current.stop(1_000)
        } catch (t: Throwable) {
            Log.w(TAG, "stop: ${t.message}")
        }
        mainHandler.post {
            broadcastConnectionState(false)
            onLinkDown()
        }
    }

    fun isConnected(): Boolean = authenticated.get() && active?.isOpen == true

    fun isListening(): Boolean = server != null

    private fun broadcastConnectionState(connected: Boolean) {
        val intent = Intent(ACTION_CONNECTION_STATE_CHANGED)
            .setPackage(appContext.packageName)
            .putExtra("connected", connected)
        appContext.sendBroadcast(intent)
    }

    // ------------------------------------------------------------- handshake

    private fun handleOpen(conn: WebSocket) {
        Log.i(TAG, "socket opened from ${conn.remoteSocketAddress}")
        handshakeStartedAt = System.currentTimeMillis()
        mainHandler.postDelayed({
            if ((active !== conn || !authenticated.get()) && conn.isOpen) {
                Log.i(TAG, "closing unauthenticated socket (4001)")
                conn.close(4001, "auth timeout")
            }
        }, AUTH_TIMEOUT_MS)
    }

    private fun handleClose(conn: WebSocket) {
        Log.i(TAG, "socket closed")
        if (active !== conn) return
        active = null
        resetKeepAliveState()
        val wasAuthenticated = authenticated.getAndSet(false)
        pendingText.clear()
        pendingBinary.clear()
        if (wasAuthenticated) {
            mainHandler.post {
                broadcastConnectionState(false)
                onLinkDown()
            }
        }
    }

    private fun handleMessage(conn: WebSocket, message: String) {
        val json = Packet.parse(message) ?: run {
            conn.close(4000, "malformed frame")
            return
        }

        if (active !== conn || !authenticated.get()) {
            performHandshake(conn, json)
            return
        }

        // Step 1 — link keep-alive echo. Transport-level, pre-main-thread, never queued.
        if (Packet.type(json) == Packet.LINK_PING) {
            keepAliveRx += 1
            val rxSnapshot = keepAliveRx
            val allowed = synchronized(keepAliveLock) {
                val now = System.currentTimeMillis()
                if (keepAliveRefillMs == 0L) {
                    keepAliveRefillMs = now
                    keepAliveTokens = 32.0
                } else if (now > keepAliveRefillMs) {
                    keepAliveTokens = minOf(32.0, keepAliveTokens + (now - keepAliveRefillMs) * 0.05)
                    keepAliveRefillMs = now
                }
                if (keepAliveWindowStartMs == 0L || now - keepAliveWindowStartMs >= 1_000L) {
                    keepAliveWindowStartMs = now
                    keepAliveWindowCount = 0
                }
                if (keepAliveTokens >= 1.0 && keepAliveWindowCount < 600) {
                    keepAliveTokens -= 1.0
                    keepAliveWindowCount += 1
                    true
                } else {
                    false
                }
            }
            if (!allowed) return
            try {
                conn.send(
                    Packet.build(
                        Packet.TYPE to Packet.LINK_PONG,
                        "seq" to Packet.long(json, "seq"),
                        "t" to Packet.long(json, "t"),
                        "rx" to rxSnapshot,
                    ),
                )
            } catch (_: Throwable) {
                Log.d(TAG, "keepalive echo dropped")
            }
            return
        }

        // Feature traffic. Dispatched on the main thread so handlers can touch
        // platform APIs (SMS, Telecom, clipboard) without extra plumbing.
        mainHandler.post { onPacket(json) }
    }

    private fun performHandshake(conn: WebSocket, json: JsonObject) {
        val type = Packet.type(json)
        Log.i(TAG, "handshake frame: $type")
        when (type) {
            Packet.PAIR -> {
                val code = Packet.string(json, "code")
                if (!BridgePrefs.consumePairingCode(appContext, code)) {
                    Log.w(TAG, "bad pairing code")
                    conn.close(4003, "bad pairing code")
                    if (BridgePrefs.currentPairingCode(appContext).isEmpty()) {
                        BridgeService.newPairingCode(appContext)
                        mainHandler.post { broadcastConnectionState(false) }
                    }
                    return
                }
                // First run only: mint the permanent token and tell the Mac this
                // device's certificate fingerprint, which it pins in its Keychain.
                val token = newToken()
                BridgePrefs.storePairedToken(appContext, token)
                BridgePrefs.storePairedMacName(
                    appContext,
                    Packet.string(json, "mac_name").ifEmpty { "Mac" },
                )
                val lanHostsArr = JsonArray().apply { collectLanIpv4Hosts().forEach { add(it) } }
                val pairOkObj = JsonObject().apply {
                    addProperty(Packet.TYPE, Packet.PAIR_OK)
                    addProperty("token", token)
                    addProperty("phone_name", android.os.Build.MODEL)
                    addProperty("cert_sha256", DeviceIdentity.fingerprint(appContext))
                    addProperty("agentPort", BridgeAgentService.TLS_PORT)
                    add("lanHosts", lanHostsArr)
                }
                conn.send(pairOkObj.toString())
                conn.send(
                    Packet.build(
                        Packet.TYPE to Packet.PAIR_CONFIRMED,
                        "phone_name" to android.os.Build.MODEL,
                    ),
                )
                finishHandshake(conn)
            }

            Packet.AUTH -> {
                val token = Packet.string(json, "token")
                val expected = BridgePrefs.pairedToken(appContext)
                if (token.isEmpty() || expected.isEmpty() ||
                    !constantTimeEquals(token, expected)
                ) {
                    Log.w(TAG, "token rejected (expectedEmpty=${expected.isEmpty()})")
                    conn.close(4002, "token rejected")
                    return
                }
                if (Packet.string(json, "mac_name").isNotEmpty()) {
                    BridgePrefs.storePairedMacName(appContext, Packet.string(json, "mac_name"))
                }
                finishHandshake(conn)
            }

            else -> conn.close(4000, "expected pair or auth")
        }
    }

    private fun finishHandshake(conn: WebSocket) {
        val previous = active
        if (previous != null && previous !== conn && previous.isOpen) {
            previous.close(4009, "replaced by new session")
        }
        active = conn
        authenticated.set(true)
        val latency = (System.currentTimeMillis() - handshakeStartedAt).coerceAtLeast(1L)
        val description = "LAN · $latency ms"
        BridgePrefs.storeLastLinkDescription(appContext, description)

        // Confirmation of the handshake. The Mac only promotes its link to
        // "connected" when this lands — never on bare TCP connect — so a rejected
        // token can never be mistaken for a working link.
        val lanHostsArr = JsonArray().apply { collectLanIpv4Hosts().forEach { add(it) } }
        val statusObj = JsonObject().apply {
            addProperty(Packet.TYPE, Packet.STATUS)
            addProperty("detail", description)
            addProperty("agentPort", BridgeAgentService.TLS_PORT)
            add("lanHosts", lanHostsArr)
        }
        conn.send(statusObj.toString())

        flushPending(conn)
        mainHandler.post {
            onLinkUp(description)
            onPaired()
            broadcastConnectionState(true)
        }
    }

    private fun flushPending(conn: WebSocket) {
        synchronized(pendingText) {
            pendingText.forEach { if (conn.isOpen) conn.send(it) }
            pendingText.clear()
        }
        synchronized(pendingBinary) {
            pendingBinary.forEach { if (conn.isOpen) conn.send(it) }
            pendingBinary.clear()
        }
    }

    private fun newToken(): String {
        val bytes = ByteArray(32)
        random.nextBytes(bytes)
        return bytes.joinToString("") { "%02x".format(it) }
    }

    /**
     * Hotspot Safeguard 5.1: Enumerates active RFC-1918 IPv4 addresses across wlan0, swlan0, ap0,
     * softap, and eth interfaces (excluding cellular rmnet/ccmni and VPN tun) so Mobile Hotspot
     * works even when ConnectivityManager.activeNetwork points to cellular.
     */
    private fun collectLanIpv4Hosts(): List<String> {
        val scored = mutableListOf<Pair<Int, String>>()
        try {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return emptyList()
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                if (!iface.isUp || iface.isLoopback) continue
                val name = iface.name?.lowercase().orEmpty()
                if (name.startsWith("rmnet") || name.startsWith("ccmni") ||
                    name.startsWith("tun") || name.startsWith("ppp") || name.startsWith("dummy")
                ) continue
                val priority = when {
                    name.startsWith("swlan") || name.startsWith("ap") || name.startsWith("softap") -> 1
                    name.startsWith("wlan") -> 2
                    name.startsWith("eth") || name.startsWith("rndis") -> 3
                    else -> 4
                }
                val addrs = iface.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr is Inet4Address && !addr.isLoopbackAddress && addr.isSiteLocalAddress) {
                        addr.hostAddress?.let { ip -> scored.add(priority to ip) }
                    }
                }
            }
        } catch (_: Throwable) {
        }
        return scored.sortedBy { it.first }.map { it.second }.distinct()
    }

    /** Compares two tokens without leaking where they differ through timing. */
    private fun constantTimeEquals(a: String, b: String): Boolean {
        if (a.length != b.length) return false
        var diff = 0
        for (i in a.indices) diff = diff or (a[i].code xor b[i].code)
        return diff == 0
    }

    // ------------------------------------------------------------------- sink

    override fun sendPacket(json: String) {
        val conn = active
        if (conn != null && authenticated.get() && conn.isOpen) {
            conn.send(json)
            return
        }
        // Offline: keep the newest frames so the Mac sees state on reconnect
        // instead of a silent gap. Bounded so memory cannot grow without limit.
        synchronized(pendingText) {
            if (pendingText.size >= MAX_QUEUED_FRAMES) pendingText.removeAt(0)
            pendingText.add(json)
        }
    }

    override fun sendBinary(data: ByteArray) {
        val conn = active
        if (conn != null && authenticated.get() && conn.isOpen) {
            conn.send(data)
            return
        }
        synchronized(pendingBinary) {
            if (pendingBinary.size >= MAX_QUEUED_FRAMES) pendingBinary.removeAt(0)
            pendingBinary.add(data)
        }
    }

    override fun sendEphemeral(data: ByteArray) {
        val conn = active ?: return
        if (authenticated.get() && conn.isOpen) {
            try {
                conn.send(data)
            } catch (_: Throwable) {
            }
        }
    }

    /** Broadcasts to every open socket; used for status frames during pairing. */
    fun broadcast(json: String) {
        server?.connections?.forEach { if (it.isOpen) it.send(json) }
    }

    /** Closes the currently authenticated peer without shutting down the listener. */
    fun dropActive() {
        val current = active
        active = null
        resetKeepAliveState()
        val wasAuth = authenticated.getAndSet(false)
        pendingText.clear()
        pendingBinary.clear()
        try {
            current?.close(4002, "unpaired")
        } catch (_: Throwable) {
        }
        if (wasAuth) {
            mainHandler.post {
                broadcastConnectionState(false)
                onLinkDown()
            }
        }
    }

    fun openSockets(): Collection<WebSocket> = server?.connections ?: emptyList()
}
