package com.androidbridge.features

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.Build
import android.util.Log
import com.androidbridge.shared.Packet

/**
 * Event-driven phone battery telemetry (zero timers / zero polling).
 * Subscribes to Android's sticky ACTION_BATTERY_CHANGED broadcast and emits a
 * deduplicated `battery` JSON packet whenever level, charging state, or power
 * source changes — plus immediately on link-up via [sendCurrent].
 */
class BatteryHandler(
    private val context: Context,
    private val sink: Packet.Sink,
    private val onSnapshot: ((Snapshot) -> Unit)? = null,
) {

    data class Snapshot(
        val level: Int,
        val charging: Boolean,
        val plugged: String,
    ) {
        fun toPacketJson(): String = Packet.build(
            Packet.TYPE to Packet.BATTERY,
            "level" to level,
            "charging" to charging,
            "plugged" to plugged,
            "tsMs" to System.currentTimeMillis(),
        )
    }

    companion object {
        private const val TAG = "AndroidBridge/battery"

        fun readCurrent(context: Context): Snapshot? {
            val intent = try {
                context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            } catch (_: Throwable) {
                null
            } ?: return null
            return parse(intent)
        }

        fun parse(intent: Intent): Snapshot? {
            val rawLevel = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
            val rawScale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100)
            if (rawLevel < 0 || rawScale <= 0) return null
            val pct = ((rawLevel * 100f) / rawScale.toFloat()).toInt().coerceIn(0, 100)
            val status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
            val pluggedInt = intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0)
            val charging = pluggedInt != 0 ||
                (status == BatteryManager.BATTERY_STATUS_CHARGING && pluggedInt != 0)
            val plugged = when (pluggedInt) {
                BatteryManager.BATTERY_PLUGGED_AC -> "ac"
                BatteryManager.BATTERY_PLUGGED_USB -> "usb"
                BatteryManager.BATTERY_PLUGGED_WIRELESS -> "wireless"
                else -> "none"
            }
            return Snapshot(level = pct, charging = charging, plugged = plugged)
        }
    }

    private var registered = false
    @Volatile
    private var lastSent: Snapshot? = null

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            if (intent?.action != Intent.ACTION_BATTERY_CHANGED) return
            val snap = parse(intent) ?: return
            emitIfNeeded(snap, force = false)
        }
    }

    fun register() {
        if (registered) return
        val filter = IntentFilter(Intent.ACTION_BATTERY_CHANGED)
        val sticky = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                context.registerReceiver(receiver, filter)
            }
        } catch (t: Throwable) {
            Log.w(TAG, "registerReceiver failed: ${t.message}")
            null
        }
        registered = true
        sticky?.let { parse(it) }?.let { emitIfNeeded(it, force = false) }
    }

    fun unregister() {
        if (!registered) return
        registered = false
        try {
            context.unregisterReceiver(receiver)
        } catch (_: Throwable) {
        }
    }

    fun sendCurrent(force: Boolean = true) {
        val snap = readCurrent(context) ?: return
        emitIfNeeded(snap, force = force)
    }

    private fun emitIfNeeded(snap: Snapshot, force: Boolean) {
        if (!force && snap == lastSent) return
        lastSent = snap
        sink.sendPacket(snap.toPacketJson())
        onSnapshot?.invoke(snap)
    }
}
