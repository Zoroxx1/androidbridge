package com.androidbridge.features

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.util.Log
import com.androidbridge.R
import com.androidbridge.shared.Packet
import com.androidbridge.ui.MainActivity
import com.google.gson.JsonObject

/**
 * Handoff — Android side (explicit share-only, zero background browser polling or exported receiver).
 * Includes Android 14-17 BAL-safe heads-up notification fallback when app is in background.
 */
class HandoffHandler(
    context: Context,
    private val sink: Packet.Sink,
) {
    companion object {
        private const val TAG = "AndroidBridge/handoff"
        private const val CHANNEL_ID = "handoff_links"
        private const val NOTIF_ID = 9401
    }

    private val appContext = context.applicationContext

    fun register() {
        // Explicit ACTION_SEND handoff is routed via MainActivity; no background polling or exported receiver.
    }

    fun unregister() = Unit

    fun sendHandoff(url: String, title: String = "") {
        val cleaned = url.trim()
        val scheme = try { Uri.parse(cleaned).scheme?.lowercase() } catch (_: Throwable) { null }
        if (scheme != "http" && scheme != "https") return
        sink.sendPacket(
            Packet.build(
                Packet.TYPE to Packet.HANDOFF,
                "url" to cleaned,
                "title" to title,
                "source" to "android",
            ),
        )
        Log.i(TAG, "sent handoff: $cleaned")
    }

    fun handlePacket(json: JsonObject) {
        val t = Packet.type(json)
        if (t != Packet.HANDOFF && t != "handoff_to_android") return
        val url = Packet.string(json, "url").trim()
        val parsed = try { Uri.parse(url) } catch (_: Throwable) { return }
        val scheme = parsed.scheme?.lowercase()
        if (scheme != "http" && scheme != "https") return

        val viewIntent = Intent(Intent.ACTION_VIEW, parsed)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

        if (MainActivity.isResumedActivity) {
            try {
                appContext.startActivity(viewIntent)
                Log.i(TAG, "opened handoff from Mac (foreground): $url")
                return
            } catch (e: Throwable) {
                Log.w(TAG, "foreground handoff open failed, falling back to notification: ${e.message}")
            }
        } else {
            // Best-effort direct launch (succeeds on older Android or when BAL exempt),
            // paired with heads-up notification so Android 14-17 BAL_BLOCK never drops the link.
            try {
                appContext.startActivity(viewIntent)
            } catch (e: Throwable) {
                Log.i(TAG, "background startActivity blocked/deferred: ${e.message}")
            }
        }

        postHandoffNotification(url, parsed.host ?: url, viewIntent)
    }

    private fun postHandoffNotification(url: String, host: String, viewIntent: Intent) {
        try {
            val mgr = appContext.getSystemService(NotificationManager::class.java) ?: return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val ch = NotificationChannel(
                    CHANNEL_ID,
                    "Tabs from Mac",
                    NotificationManager.IMPORTANCE_HIGH,
                )
                mgr.createNotificationChannel(ch)
            }
            val pi = PendingIntent.getActivity(
                appContext,
                NOTIF_ID,
                viewIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(appContext, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(appContext)
            }
            val notif = builder
                .setSmallIcon(R.drawable.ic_stat_bridge)
                .setContentTitle("Open Tab from Mac")
                .setContentText(host)
                .setAutoCancel(true)
                .setContentIntent(pi)
                .build()
            mgr.notify(NOTIF_ID, notif)
            Log.i(TAG, "posted BAL-safe handoff notification: $url")
        } catch (e: Throwable) {
            Log.w(TAG, "handoff notification failed: ${e.message}")
        }
    }
}
