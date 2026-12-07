package com.androidbridge.features

import android.os.Handler
import android.os.HandlerThread
import com.androidbridge.shared.Packet

/**
 * Sends a 260-byte zeroed `KPA0` frame at 30 Hz (33 ms) over the existing WebSocket
 * during wireless casts when `flag_cast_pacer` is enabled on Mac.
 * Bypasses offline queuing and activity accounting via `Packet.Sink.sendEphemeral`.
 */
class CastPacer(private val sink: Packet.Sink) {
    private val payload = ByteArray(260).apply {
        this[0] = 0x4B // 'K'
        this[1] = 0x50 // 'P'
        this[2] = 0x41 // 'A'
        this[3] = 0x30 // '0'
    }

    private var thread: HandlerThread? = null
    private var handler: Handler? = null
    private var running = false

    private val tick = object : Runnable {
        override fun run() {
            if (!running) return
            sink.sendEphemeral(payload)
            handler?.postDelayed(this, INTERVAL_MS)
        }
    }

    @Synchronized
    fun setCastActive(active: Boolean, isWireless: Boolean, enabled: Boolean) {
        val shouldRun = active && isWireless && enabled
        if (shouldRun == running) return
        if (shouldRun) {
            running = true
            val ht = HandlerThread("CastPacer", android.os.Process.THREAD_PRIORITY_AUDIO)
            ht.start()
            val h = Handler(ht.looper)
            thread = ht
            handler = h
            h.post(tick)
        } else {
            stop()
        }
    }

    @Synchronized
    fun stop() {
        running = false
        handler?.removeCallbacks(tick)
        handler = null
        thread?.quitSafely()
        thread = null
    }

    companion object {
        private const val INTERVAL_MS = 33L
    }
}
