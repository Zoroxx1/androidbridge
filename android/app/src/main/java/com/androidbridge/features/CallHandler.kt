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
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors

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
    private var callActiveOrRinging = false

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

    private val onRing: (String?) -> Unit = { number ->
        if (enabled()) {
            callActiveOrRinging = true
            val resolved = number?.takeIf { it.isNotEmpty() } ?: lastNumber
            val now = System.currentTimeMillis()
            val isDuplicate = (now - lastRingAt < RING_DEBOUNCE_MS) &&
                (resolved.isNullOrEmpty() || resolved == lastRingNumber)
            if (!isDuplicate) {
                lastRingAt = now
                lastRingNumber = resolved
                emitIncomingCall(resolved)
            }
        }
    }

    private fun onCallOffhook() {
        if (!enabled()) return
        callActiveOrRinging = true
        val num = lastNumber ?: lastRingNumber ?: ""
        sink.sendPacket(
            Packet.build(
                Packet.TYPE to Packet.CALL_STATE,
                "state" to "active",
                "from" to num,
                "contact_name" to contactName(num),
            ),
        )
    }

    private fun onCallIdle() {
        val wasActive = callActiveOrRinging || isAudioActive
        callActiveOrRinging = false
        stopAudioRelay()
        scheduleAudioModeRecovery()
        if (wasActive) {
            sink.sendPacket(Packet.build(Packet.TYPE to Packet.CALL_ENDED))
            Log.d("CallHandler", "Call ended — notified Mac")
            onCallEnded()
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

    private fun emitIncomingCall(number: String?) {
        val from = number ?: "unknown"
        Log.d("CallHandler", "Ringing from $from")
        sink.sendPacket(
            Packet.build(
                Packet.TYPE to Packet.INCOMING_CALL,
                "from" to from,
                "contact_name" to contactName(from),
                "contact_photo" to contactPhoto(from),
            ),
        )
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
            lastNumber = cleaned
            callActiveOrRinging = true
            sink.sendPacket(
                Packet.build(
                    Packet.TYPE to Packet.CALL_STATE,
                    "state" to "dialing",
                    "from" to cleaned,
                    "contact_name" to contactName(cleaned),
                    "contact_photo" to contactPhoto(cleaned),
                ),
            )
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
            val num = lastRingNumber ?: lastNumber ?: ""
            sink.sendPacket(
                Packet.build(
                    Packet.TYPE to Packet.CALL_STATE,
                    "state" to "active",
                    "from" to num,
                    "contact_name" to contactName(num),
                ),
            )
        } catch (t: Throwable) {
            Log.w(TAG, "accept failed: ${t.message}")
        }
    }

    private fun endOrDeclineCall() {
        callActiveOrRinging = false
        stopAudioRelay()
        scheduleAudioModeRecovery()
        try {
            @Suppress("DEPRECATION")
            telecom.endCall()
            Log.i(TAG, "ended/declined call from Mac")
            sink.sendPacket(Packet.build(Packet.TYPE to Packet.CALL_ENDED))
            onCallEnded()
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
            if (audioManager.mode != AudioManager.MODE_IN_CALL) {
                audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
            }
            @Suppress("DEPRECATION")
            audioManager.isSpeakerphoneOn = true
        } catch (_: Throwable) {
        }
        track.play()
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

    private fun contactPhoto(number: String): String {
        if (!hasPermission(Manifest.permission.READ_CONTACTS)) return ""
        if (normalized(number).isEmpty()) return ""

        var contactId: Long? = null
        appContext.contentResolver.query(
            lookupUri(number),
            arrayOf(ContactsContract.PhoneLookup._ID),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) contactId = cursor.getLong(0)
        }
        val id = contactId ?: return ""
        val photoUri = ContactsContract.Contacts.CONTENT_URI.buildUpon()
            .appendPath(id.toString())
            .build()

        val stream = try {
            ContactsContract.Contacts.openContactPhotoInputStream(
                appContext.contentResolver,
                photoUri,
            )
        } catch (t: Throwable) {
            null
        } ?: return ""

        stream.use { input ->
            val bitmap = android.graphics.BitmapFactory.decodeStream(input) ?: return ""
            val scaled = Bitmap.createScaledBitmap(bitmap, 128, 128, true)
            val out = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.PNG, 100, out)
            if (scaled !== bitmap) bitmap.recycle()
            scaled.recycle()
            return Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
        }
    }

    fun isFeature(): Feature = Feature.CALLS
}
