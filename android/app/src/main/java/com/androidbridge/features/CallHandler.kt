package com.androidbridge.features

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import android.net.Uri
import android.os.Build
import android.provider.CallLog
import android.provider.ContactsContract
import android.telecom.TelecomManager
import android.telephony.PhoneStateListener
import android.telephony.TelephonyCallback
import android.telephony.TelephonyManager
import android.util.Base64
import android.util.Log
import com.androidbridge.shared.Feature
import com.androidbridge.shared.Packet
import com.google.gson.JsonObject
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

/**
 * Call control & low-latency bidirectional call audio relay — Android side.
 *
 * Emits `call_state` (dialing / ringing / active) and `call_ended` so the Mac shows
 * live call status, a ticking duration timer, Mute, and End Call / Hang Up controls,
 * and triggers a post-call log sync so Recents reflects the exact call duration.
 */
class CallHandler(
    context: Context,
    private val sink: Packet.Sink,
    private val enabled: () -> Boolean,
    private val onCallEnded: () -> Unit = {},
) {
    companion object {
        private const val TAG = "AndroidBridge/calls"
        private const val SAMPLE_RATE = 16_000
        private const val CHUNK_BYTES = 640 // 20ms @ 16kHz 16-bit mono
        private const val RING_DEBOUNCE_MS = 4_000L
        private const val DIALING_TIMEOUT_MS = 8_000L
        private const val HEARTBEAT_INTERVAL_MS = 5_000L
    }

    enum class CallPhase(val wireName: String) {
        IDLE("idle"),
        RINGING("ringing"),
        DIALING("dialing"),
        ACTIVE("active"),
        HELD("held"),
    }

    private val appContext = context.applicationContext
    private val telephony =
        appContext.getSystemService(Context.TELEPHONY_SERVICE) as TelephonyManager
    private val telecom =
        appContext.getSystemService(Context.TELECOM_SERVICE) as TelecomManager
    private val audioManager =
        appContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val ioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    @Volatile
    private var lastNumber: String? = null

    @Volatile
    private var lastRingAt = 0L

    @Volatile
    private var lastRingNumber: String? = null

    @Volatile
    private var lastCallEndedAt = 0L

    @Volatile
    private var callActiveOrRinging = false

    @Volatile
    private var emittedActiveForCurrentCall = false

    @Volatile
    private var emittedActiveNumber: String? = null

    @Volatile
    private var currentPhase: CallPhase = CallPhase.IDLE

    @Volatile
    private var hasSystemInCallNotification: Boolean = false

    private val activeDialerKeys = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    private var dialingTimeoutJob: Job? = null
    private var heartbeatJob: Job? = null
    private var scoStarted = false

    private val callGeneration = AtomicLong(0L)
    private val stateMutex = Mutex()

    @Volatile
    var isAudioActive: Boolean = false
        private set

    private val audioLock = Any()
    private var audioRecord: AudioRecord? = null
    private var audioTrack: AudioTrack? = null
    private var echoCanceler: AcousticEchoCanceler? = null
    private var noiseSuppressor: NoiseSuppressor? = null
    private var audioJob: Job? = null

    @Suppress("DEPRECATION")
    private var legacyListener: PhoneStateListener? = null
    private var modernCallback: TelephonyCallback? = null
    private var numberReceiver: BroadcastReceiver? = null

    private fun clearCallIdentifiers() {
        lastNumber = null
        lastRingNumber = null
        lastRingAt = 0L
        emittedActiveForCurrentCall = false
        emittedActiveNumber = null
        lastCallEndedAt = System.currentTimeMillis()
    }

    private fun transitionPhase(newPhase: CallPhase, source: String) {
        val prev = currentPhase
        if (prev != newPhase) {
            currentPhase = newPhase
            Log.i(TAG, "call_phase from=${prev.wireName} to=${newPhase.wireName} source=$source")
        }
        if (newPhase == CallPhase.DIALING) {
            armDialingTimeout(callGeneration.get())
        } else {
            dialingTimeoutJob?.cancel()
            dialingTimeoutJob = null
        }
        if (newPhase == CallPhase.IDLE) {
            heartbeatJob?.cancel()
            heartbeatJob = null
        } else {
            ensureHeartbeatRunning()
        }
    }

    private fun armDialingTimeout(gen: Long) {
        dialingTimeoutJob?.cancel()
        dialingTimeoutJob = ioScope.launch {
            kotlinx.coroutines.delay(DIALING_TIMEOUT_MS)
            if (callGeneration.get() == gen && callActiveOrRinging && currentPhase == CallPhase.DIALING) {
                transitionPhase(CallPhase.ACTIVE, "timeout")
                emitPhaseStateLocked(CallPhase.ACTIVE, lastNumber ?: lastRingNumber ?: "")
            }
        }
    }

    private fun ensureHeartbeatRunning() {
        if (heartbeatJob?.isActive == true) return
        heartbeatJob = ioScope.launch {
            while (isActive && callActiveOrRinging && currentPhase != CallPhase.IDLE) {
                kotlinx.coroutines.delay(HEARTBEAT_INTERVAL_MS)
                if (!callActiveOrRinging || currentPhase == CallPhase.IDLE) break
                val num = lastNumber ?: lastRingNumber ?: ""
                emitPhaseStateLocked(currentPhase, num, includePhoto = false)
            }
        }
    }

    private suspend fun emitPhaseStateLocked(phase: CallPhase, num: String, includePhoto: Boolean = true) {
        stateMutex.withLock {
            if (!callActiveOrRinging && phase != CallPhase.IDLE) return
            sink.sendPacket(
                Packet.build(
                    Packet.TYPE to Packet.CALL_STATE,
                    "state" to phase.wireName,
                    "phase" to phase.wireName,
                    "from" to num,
                    "contact_name" to contactName(num),
                    "contact_photo" to (if (includePhoto) contactPhoto(num) else ""),
                ),
            )
        }
    }

    fun onDialerNotificationPosted(
        key: String,
        ongoing: Boolean,
        hasChronometer: Boolean,
    ) {
        if (ongoing) {
            activeDialerKeys.add(key)
        } else {
            activeDialerKeys.remove(key)
        }
        hasSystemInCallNotification = activeDialerKeys.isNotEmpty()
        if (!enabled() || !callActiveOrRinging || !ongoing) return

        val gen = callGeneration.get()
        if (hasChronometer && (currentPhase == CallPhase.DIALING || currentPhase == CallPhase.RINGING || currentPhase == CallPhase.HELD)) {
            transitionPhase(CallPhase.ACTIVE, "nls")
            val num = lastNumber ?: lastRingNumber ?: ""
            ioScope.launch {
                if (callGeneration.get() == gen && callActiveOrRinging) {
                    emitPhaseStateLocked(CallPhase.ACTIVE, num)
                }
            }
        } else if (!hasChronometer && currentPhase == CallPhase.ACTIVE) {
            transitionPhase(CallPhase.HELD, "nls")
            val num = lastNumber ?: lastRingNumber ?: ""
            ioScope.launch {
                if (callGeneration.get() == gen && callActiveOrRinging) {
                    emitPhaseStateLocked(CallPhase.HELD, num, includePhoto = false)
                }
            }
        }
    }

    fun onDialerNotificationRemoved(key: String) {
        activeDialerKeys.remove(key)
        hasSystemInCallNotification = activeDialerKeys.isNotEmpty()
        if (!hasSystemInCallNotification && callActiveOrRinging && hasPermission(Manifest.permission.READ_PHONE_STATE)) {
            val isIdle = try {
                @Suppress("DEPRECATION")
                telephony.callState == TelephonyManager.CALL_STATE_IDLE
            } catch (_: Throwable) {
                false
            }
            if (isIdle) {
                onCallIdle(source = "nls")
            }
        }
    }

    private fun nextOrCurrentCallGeneration(): Long {
        if (!callActiveOrRinging) {
            emittedActiveForCurrentCall = false
            emittedActiveNumber = null
            return callGeneration.incrementAndGet()
        }
        return callGeneration.get()
    }

    private val onRing: (String?) -> Unit = { number ->
        if (enabled()) {
            val gen = nextOrCurrentCallGeneration()
            callActiveOrRinging = true
            transitionPhase(CallPhase.RINGING, "state")
            val resolved = number?.takeIf { it.isNotEmpty() } ?: lastNumber
            val now = System.currentTimeMillis()
            val isDuplicate = (now - lastRingAt < RING_DEBOUNCE_MS) &&
                (resolved.isNullOrEmpty() || resolved == lastRingNumber)
            if (!isDuplicate) {
                lastRingAt = now
                if (!resolved.isNullOrEmpty()) {
                    lastNumber = resolved
                    lastRingNumber = resolved
                }
                emitIncomingCall(resolved, gen)
            }
        }
    }

    private fun onCallOffhook() {
        if (!enabled()) return
        val gen = nextOrCurrentCallGeneration()
        callActiveOrRinging = true
        // F5a: Always start OFFHOOK in dialing; NLS chronometer (primary) or 8s safety net promotes to active.
        val phaseToEmit = if (currentPhase == CallPhase.ACTIVE || currentPhase == CallPhase.HELD) {
            currentPhase
        } else {
            transitionPhase(CallPhase.DIALING, "state")
            CallPhase.DIALING
        }
        val directNum = lastNumber?.takeIf { it.isNotEmpty() }
            ?: lastRingNumber?.takeIf { it.isNotEmpty() }
        ioScope.launch {
            emitOffhookCallState(gen, phaseToEmit, directNum, retryOutgoingLookup = directNum == null)
        }
    }

    private suspend fun emitOffhookCallState(
        gen: Long,
        phase: CallPhase,
        directNum: String?,
        retryOutgoingLookup: Boolean,
    ) {
        var needsDelayedOutgoingRetry = false
        stateMutex.withLock {
            if (callGeneration.get() != gen || !callActiveOrRinging) return
            val resolvedNum = directNum
                ?: lastNumber?.takeIf { it.isNotEmpty() }
                ?: lastRingNumber?.takeIf { it.isNotEmpty() }
                ?: resolveRecentOutgoingNumber()
            val num = resolvedNum ?: ""
            if (num.isNotEmpty()) {
                lastNumber = num
            }
            if (emittedActiveForCurrentCall && num == emittedActiveNumber && currentPhase == phase) {
                return
            }
            if (num.isEmpty() && retryOutgoingLookup) {
                needsDelayedOutgoingRetry = true
            }
            emittedActiveForCurrentCall = true
            emittedActiveNumber = num
            sink.sendPacket(
                Packet.build(
                    Packet.TYPE to Packet.CALL_STATE,
                    "state" to phase.wireName,
                    "phase" to phase.wireName,
                    "from" to num,
                    "contact_name" to contactName(num),
                    "contact_photo" to contactPhoto(num),
                ),
            )
        }
        if (needsDelayedOutgoingRetry) {
            kotlinx.coroutines.delay(450L)
            if (callGeneration.get() != gen || !callActiveOrRinging) return
            val lateNum = lastNumber?.takeIf { it.isNotEmpty() }
                ?: resolveRecentOutgoingNumber()
            if (!lateNum.isNullOrEmpty()) {
                stateMutex.withLock {
                    if (callGeneration.get() != gen || !callActiveOrRinging) return
                    lastNumber = lateNum
                    if (emittedActiveNumber != lateNum) {
                        val cur = currentPhase
                        emittedActiveForCurrentCall = true
                        emittedActiveNumber = lateNum
                        sink.sendPacket(
                            Packet.build(
                                Packet.TYPE to Packet.CALL_STATE,
                                "state" to cur.wireName,
                                "phase" to cur.wireName,
                                "from" to lateNum,
                                "contact_name" to contactName(lateNum),
                                "contact_photo" to contactPhoto(lateNum),
                            ),
                        )
                    }
                }
            }
        }
    }

    private fun onCallIdle(source: String = "state") {
        val wasActive = callActiveOrRinging || isAudioActive || currentPhase != CallPhase.IDLE
        callActiveOrRinging = false
        activeDialerKeys.clear()
        hasSystemInCallNotification = false
        transitionPhase(CallPhase.IDLE, source)
        clearCallIdentifiers()
        callGeneration.incrementAndGet()
        stopAudioRelay()
        scheduleAudioModeRecovery()
        if (wasActive) {
            ioScope.launch {
                stateMutex.withLock {
                    sink.sendPacket(Packet.build(Packet.TYPE to Packet.CALL_ENDED))
                    Log.d("CallHandler", "Call ended ($source) — notified Mac")
                    onCallEnded()
                }
            }
        }
    }

    @Suppress("DEPRECATION")
    private val legacy = object : PhoneStateListener() {
        override fun onCallStateChanged(state: Int, phoneNumber: String?) {
            when (state) {
                TelephonyManager.CALL_STATE_RINGING -> {
                    if (!phoneNumber.isNullOrEmpty()) lastNumber = phoneNumber
                    onRing(phoneNumber)
                }
                TelephonyManager.CALL_STATE_OFFHOOK -> onCallOffhook()
                TelephonyManager.CALL_STATE_IDLE -> onCallIdle()
            }
        }
    }

    private val modern: TelephonyCallback by lazy {
        object : TelephonyCallback(), TelephonyCallback.CallStateListener {
            override fun onCallStateChanged(state: Int) {
                when (state) {
                    TelephonyManager.CALL_STATE_RINGING -> onRing(lastNumber)
                    TelephonyManager.CALL_STATE_OFFHOOK -> onCallOffhook()
                    TelephonyManager.CALL_STATE_IDLE -> onCallIdle()
                }
            }
        }
    }

    private val phoneStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context, intent: Intent) {
            if (intent.action != TelephonyManager.ACTION_PHONE_STATE_CHANGED) return
            val state = intent.getStringExtra(TelephonyManager.EXTRA_STATE)
            @Suppress("DEPRECATION")
            val number = intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER)

            if (!number.isNullOrEmpty()) lastNumber = number
            when (state) {
                TelephonyManager.EXTRA_STATE_RINGING -> onRing(number ?: lastNumber)
                TelephonyManager.EXTRA_STATE_OFFHOOK -> onCallOffhook()
                TelephonyManager.EXTRA_STATE_IDLE -> onCallIdle()
            }
        }
    }

    fun register() {
        if (numberReceiver == null) {
            val filter = IntentFilter(TelephonyManager.ACTION_PHONE_STATE_CHANGED)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                appContext.registerReceiver(phoneStateReceiver, filter, Context.RECEIVER_EXPORTED)
            } else {
                appContext.registerReceiver(phoneStateReceiver, filter)
            }
            numberReceiver = phoneStateReceiver
        }

        if (legacyListener != null || modernCallback != null) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                val callback = modern
                modernCallback = callback
                telephony.registerTelephonyCallback(Executors.newSingleThreadExecutor(), callback)
            } catch (t: Throwable) {
                Log.w(TAG, "registerTelephonyCallback failed, falling back: ${t.message}")
                listenForCallState()
            }
        } else {
            listenForCallState()
        }
        Log.i(TAG, "listening for calls")
    }

    @Suppress("DEPRECATION")
    private fun listenForCallState() {
        if (legacyListener != null) return
        val listener = legacy
        legacyListener = listener
        telephony.listen(listener, PhoneStateListener.LISTEN_CALL_STATE)
    }

    fun unregister() {
        stopAudioRelay()
        numberReceiver?.let {
            try {
                appContext.unregisterReceiver(it)
            } catch (t: Throwable) {
                Log.w(TAG, "unregister receiver: ${t.message}")
            }
        }
        numberReceiver = null

        modernCallback?.let {
            try {
                telephony.unregisterTelephonyCallback(it)
            } catch (t: Throwable) {
                Log.w(TAG, "unregister callback: ${t.message}")
            }
        }
        @Suppress("DEPRECATION")
        legacyListener?.let {
            try {
                telephony.listen(it, PhoneStateListener.LISTEN_NONE)
            } catch (t: Throwable) {
                Log.w(TAG, "unregister listener: ${t.message}")
            }
        }
        modernCallback = null
        legacyListener = null
    }

    private fun emitIncomingCall(number: String?, gen: Long) {
        val from = number ?: "unknown"
        Log.d("CallHandler", "Ringing from $from")
        ioScope.launch {
            stateMutex.withLock {
                if (callGeneration.get() != gen || !callActiveOrRinging) return@withLock
                sink.sendPacket(
                    Packet.build(
                        Packet.TYPE to Packet.INCOMING_CALL,
                        "from" to from,
                        "contact_name" to contactName(from),
                        "contact_photo" to contactPhoto(from),
                    ),
                )
            }
        }
    }

    fun handlePacket(json: JsonObject) {
        if (!enabled()) return
        when (Packet.type(json)) {
            Packet.CALL_ACTION -> when (Packet.string(json, "action")) {
                "accept" -> acceptCall()
                "decline", "hangup", "end" -> endOrDeclineCall()
                "mute" -> {
                    val muted = json.get("muted")?.asBoolean ?: false
                    try {
                        audioManager.isMicrophoneMute = muted
                    } catch (_: Throwable) {
                    }
                }
            }
            Packet.DIAL_OUT -> dialOut(Packet.string(json, "number"))
            Packet.AUDIO_START -> startAudioRelay()
            Packet.AUDIO_STOP -> stopAudioRelay()
        }
    }

    fun handleBinary(bytes: ByteArray) {
        if (!isAudioActive || !enabled()) return
        val track = audioTrack ?: return
        try {
            track.write(bytes, 0, bytes.size, AudioTrack.WRITE_NON_BLOCKING)
        } catch (t: Throwable) {
            Log.w(TAG, "audio track write failed: ${t.message}")
        }
    }

    private fun dialOut(number: String) {
        val cleaned = normalized(number)
        if (cleaned.isEmpty()) return
        if (!hasPermission(Manifest.permission.CALL_PHONE)) {
            Log.w(TAG, "CALL_PHONE permission missing — cannot dial $cleaned")
            return
        }
        try {
            clearCallIdentifiers()
            val gen = callGeneration.incrementAndGet()
            lastNumber = cleaned
            callActiveOrRinging = true
            transitionPhase(CallPhase.DIALING, "state")
            ioScope.launch {
                stateMutex.withLock {
                    if (callGeneration.get() != gen || !callActiveOrRinging) return@withLock
                    sink.sendPacket(
                        Packet.build(
                            Packet.TYPE to Packet.CALL_STATE,
                            "state" to "dialing",
                            "phase" to "dialing",
                            "from" to cleaned,
                            "contact_name" to contactName(cleaned),
                            "contact_photo" to contactPhoto(cleaned),
                        ),
                    )
                }
            }
            val uri = Uri.parse("tel:${Uri.encode(cleaned)}")
            try {
                // TelecomManager.placeCall is exempt from Android 10+ Background Activity Launch (BAL) blocks.
                telecom.placeCall(uri, android.os.Bundle())
                Log.i(TAG, "Placed call via TelecomManager to $cleaned")
            } catch (placeErr: Throwable) {
                Log.w(TAG, "telecom.placeCall failed (${placeErr.message}), falling back to ACTION_CALL")
                val intent = Intent(Intent.ACTION_CALL, uri)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                appContext.startActivity(intent)
            }
        } catch (t: Throwable) {
            Log.w(TAG, "dialOut failed: ${t.message}")
        }
    }

    private fun acceptCall() {
        try {
            @Suppress("DEPRECATION")
            telecom.acceptRingingCall()
            Log.i(TAG, "accepted from Mac")
            val gen = nextOrCurrentCallGeneration()
            val num = lastRingNumber ?: lastNumber ?: ""
            transitionPhase(CallPhase.DIALING, "state")
            ioScope.launch {
                stateMutex.withLock {
                    if (callGeneration.get() != gen) return@withLock
                    emittedActiveForCurrentCall = true
                    emittedActiveNumber = num
                    sink.sendPacket(
                        Packet.build(
                            Packet.TYPE to Packet.CALL_STATE,
                            "state" to "dialing",
                            "phase" to "dialing",
                            "from" to num,
                            "contact_name" to contactName(num),
                            "contact_photo" to contactPhoto(num),
                        ),
                    )
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "accept failed: ${t.message}")
        }
    }

    private fun endOrDeclineCall() {
        callActiveOrRinging = false
        activeDialerKeys.clear()
        hasSystemInCallNotification = false
        transitionPhase(CallPhase.IDLE, "state")
        clearCallIdentifiers()
        callGeneration.incrementAndGet()
        stopAudioRelay()
        scheduleAudioModeRecovery()
        try {
            @Suppress("DEPRECATION")
            telecom.endCall()
            Log.i(TAG, "ended/declined call from Mac")
            ioScope.launch {
                stateMutex.withLock {
                    sink.sendPacket(Packet.build(Packet.TYPE to Packet.CALL_ENDED))
                    onCallEnded()
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "endCall failed: ${t.message}")
        }
    }

    private fun startAudioRelay() {
        synchronized(audioLock) {
            if (!callActiveOrRinging) {
                Log.d(TAG, "Ignoring startAudioRelay while call is idle")
                return
            }
            if (hasSystemInCallNotification) {
                Log.i(TAG, "Gating mic relay: SIM/InCallUI telephony call is active")
                sink.sendPacket(
                    Packet.build(
                        Packet.TYPE to Packet.AUDIO_STOP,
                        "reason" to "sim_call_active",
                    ),
                )
                return
            }
            if (audioJob != null || audioRecord != null) return
            if (!hasPermission(Manifest.permission.RECORD_AUDIO)) {
                Log.w(TAG, "RECORD_AUDIO missing — cannot start audio relay")
                return
            }
            isAudioActive = true
            ensureAudioTrack()

            val minBuf = AudioRecord.getMinBufferSize(
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
            ).coerceAtLeast(CHUNK_BYTES * 2)

            val record = try {
                AudioRecord(
                    MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    minBuf,
                )
            } catch (t: Throwable) {
                Log.w(TAG, "AudioRecord init failed: ${t.message}")
                stopAudioRelay()
                return
            }

            if (record.state != AudioRecord.STATE_INITIALIZED) {
                record.release()
                stopAudioRelay()
                return
            }

            try {
                if (AcousticEchoCanceler.isAvailable()) {
                    echoCanceler = AcousticEchoCanceler.create(record.audioSessionId)?.apply {
                        enabled = true
                    }
                }
                if (NoiseSuppressor.isAvailable()) {
                    noiseSuppressor = NoiseSuppressor.create(record.audioSessionId)?.apply {
                        enabled = true
                    }
                }
            } catch (_: Throwable) {
            }

            audioRecord = record
            sink.sendPacket(Packet.build(Packet.TYPE to Packet.AUDIO_START))
            record.startRecording()

            audioJob = ioScope.launch {
                android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_AUDIO)
                val buffer = ByteArray(CHUNK_BYTES)
                while (isActive && isAudioActive) {
                    val read = record.read(buffer, 0, buffer.size)
                    if (read > 0) {
                        sink.sendBinary(buffer.copyOf(read))
                    }
                }
            }
            Log.i(TAG, "call audio relay started (16kHz mono, 20ms frames)")
        }
    }

    private fun ensureAudioTrack() {
        if (audioTrack != null) return
        val minBuf = AudioTrack.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        ).coerceAtLeast(CHUNK_BYTES * 2)

        val track = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build(),
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setSampleRate(SAMPLE_RATE)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .build(),
            )
            .setBufferSizeInBytes(minBuf)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
            .build()

        audioTrack = track
        try {
            val hasBtPermission = Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
                hasPermission(Manifest.permission.BLUETOOTH_CONNECT)
            val hasScoTarget = hasBtPermission && hasBluetoothScoDevice()
            if (hasScoTarget) {
                @Suppress("DEPRECATION")
                audioManager.startBluetoothSco()
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = true
                scoStarted = true
            }
            // Ordering rule: startBluetoothSco() MUST run before MODE_IN_COMMUNICATION.
            if (audioManager.mode != AudioManager.MODE_IN_CALL) {
                audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
            }
            if (!hasScoTarget) {
                @Suppress("DEPRECATION")
                audioManager.isSpeakerphoneOn = true
            }
        } catch (_: Throwable) {
        }
        track.play()
    }

    private fun hasBluetoothScoDevice(): Boolean {
        return try {
            audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any { dev ->
                dev.type == android.media.AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                    dev.type == android.media.AudioDeviceInfo.TYPE_BLE_HEADSET
            }
        } catch (_: Throwable) {
            false
        }
    }

    fun stopAudioRelay() {
        val wasActive: Boolean
        synchronized(audioLock) {
            wasActive = isAudioActive || audioJob != null || audioRecord != null || audioTrack != null
            isAudioActive = false
            audioJob?.cancel()
            audioJob = null
            try {
                echoCanceler?.release()
                noiseSuppressor?.release()
            } catch (_: Throwable) {
            }
            echoCanceler = null
            noiseSuppressor = null
            try {
                audioRecord?.stop()
                audioRecord?.release()
            } catch (_: Throwable) {
            }
            audioRecord = null
            try {
                audioTrack?.stop()
                audioTrack?.release()
            } catch (_: Throwable) {
            }
            audioTrack = null
        }
        resetPhoneAudioRoutingIfNeeded()
        if (wasActive) {
            sink.sendPacket(Packet.build(Packet.TYPE to Packet.AUDIO_STOP))
            Log.i(TAG, "audio relay stopped")
        }
    }

    private fun resetPhoneAudioRoutingIfNeeded() {
        try {
            audioManager.isMicrophoneMute = false
            if (scoStarted) {
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = false
                @Suppress("DEPRECATION")
                audioManager.stopBluetoothSco()
                scoStarted = false
            }
            @Suppress("DEPRECATION")
            audioManager.isSpeakerphoneOn = false
            if (audioManager.mode == AudioManager.MODE_IN_COMMUNICATION) {
                audioManager.mode = AudioManager.MODE_NORMAL
            }
        } catch (_: Throwable) {
        }
    }

    private fun scheduleAudioModeRecovery() {
        ioScope.launch {
            kotlinx.coroutines.delay(1_200L)
            if (!callActiveOrRinging && !isAudioActive) {
                resetPhoneAudioRoutingIfNeeded()
            }
        }
    }

    private fun hasPermission(permission: String): Boolean =
        appContext.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    private fun normalized(number: String): String =
        number.filter { it.isDigit() || it == '+' || it == '*' || it == '#' }

    private fun lookupUri(number: String): Uri =
        Uri.withAppendedPath(
            ContactsContract.PhoneLookup.CONTENT_FILTER_URI,
            Uri.encode(normalized(number)),
        )

    private fun contactName(number: String): String {
        if (!hasPermission(Manifest.permission.READ_CONTACTS)) return ""
        if (normalized(number).isEmpty()) return ""

        appContext.contentResolver.query(
            lookupUri(number),
            arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) return cursor.getString(0) ?: ""
        }
        return ""
    }

    private fun resolveRecentOutgoingNumber(): String? {
        if (!hasPermission(Manifest.permission.READ_CALL_LOG)) return null
        val minDate = maxOf(lastCallEndedAt + 1L, System.currentTimeMillis() - 10_000L)
        return try {
            appContext.contentResolver.query(
                CallLog.Calls.CONTENT_URI,
                arrayOf(CallLog.Calls.NUMBER, CallLog.Calls.DATE),
                "${CallLog.Calls.TYPE} = ? AND ${CallLog.Calls.DATE} >= ?",
                arrayOf(CallLog.Calls.OUTGOING_TYPE.toString(), minDate.toString()),
                "${CallLog.Calls.DATE} DESC",
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val raw = cursor.getString(0) ?: ""
                    normalized(raw).takeIf { it.isNotEmpty() }
                } else {
                    null
                }
            }
        } catch (_: Throwable) {
            null
        }
    }

    internal fun contactPhoto(number: String): String {
        if (!hasPermission(Manifest.permission.READ_CONTACTS)) return ""
        if (normalized(number).isEmpty()) return ""

        val projection = arrayOf(
            ContactsContract.PhoneLookup.CONTACT_ID,
            ContactsContract.PhoneLookup.PHOTO_URI,
            ContactsContract.PhoneLookup.PHOTO_THUMBNAIL_URI,
        )
        try {
            appContext.contentResolver.query(
                lookupUri(number),
                projection,
                null,
                null,
                null,
            )?.use { cursor ->
                val idIdx = cursor.getColumnIndex(ContactsContract.PhoneLookup.CONTACT_ID)
                val photoIdx = cursor.getColumnIndex(ContactsContract.PhoneLookup.PHOTO_URI)
                val thumbIdx = cursor.getColumnIndex(ContactsContract.PhoneLookup.PHOTO_THUMBNAIL_URI)

                while (cursor.moveToNext()) {
                    val contactId = if (idIdx >= 0 && !cursor.isNull(idIdx)) cursor.getLong(idIdx) else -1L
                    val photoUriStr = if (photoIdx >= 0) cursor.getString(photoIdx) else null
                    val thumbUriStr = if (thumbIdx >= 0) cursor.getString(thumbIdx) else null

                    if (contactId > 0L) {
                        val contactUri = ContactsContract.Contacts.CONTENT_URI.buildUpon()
                            .appendPath(contactId.toString())
                            .build()
                        val encoded = decodeAndEncodePhoto128 {
                            ContactsContract.Contacts.openContactPhotoInputStream(
                                appContext.contentResolver,
                                contactUri,
                                true,
                            )
                        }
                        if (encoded.isNotEmpty()) return encoded
                    }
                    if (!photoUriStr.isNullOrBlank()) {
                        val encoded = decodeAndEncodePhoto128 {
                            appContext.contentResolver.openInputStream(Uri.parse(photoUriStr))
                        }
                        if (encoded.isNotEmpty()) return encoded
                    }
                    if (!thumbUriStr.isNullOrBlank()) {
                        val encoded = decodeAndEncodePhoto128 {
                            appContext.contentResolver.openInputStream(Uri.parse(thumbUriStr))
                        }
                        if (encoded.isNotEmpty()) return encoded
                    }
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "contactPhoto failed: ${t.message}")
        }
        return ""
    }

    private fun decodeAndEncodePhoto128(openStream: () -> InputStream?): String {
        val stream = try {
            openStream()
        } catch (_: Throwable) {
            null
        } ?: return ""

        return try {
            stream.use { input ->
                val bitmap = android.graphics.BitmapFactory.decodeStream(input) ?: return ""
                val scaled = Bitmap.createScaledBitmap(bitmap, 128, 128, true)
                val out = ByteArrayOutputStream()
                scaled.compress(Bitmap.CompressFormat.PNG, 100, out)
                if (scaled !== bitmap) bitmap.recycle()
                scaled.recycle()
                Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
            }
        } catch (_: Throwable) {
            ""
        }
    }

    fun isFeature(): Feature = Feature.CALLS
}
