package com.androidbridge.features

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.androidbridge.service.BridgeAccessibilityService
import com.androidbridge.shared.Packet
import com.google.gson.JsonObject

/**
 * Handoff — Android side.
 *
 * Outbound: intercepts shared http/https URLs and sends
 *   {"type":"handoff","url":"<url>","title":"<page title>","source":"android"}
 *
 * Inbound: opens a URL sent from Mac in the phone's default browser.
 */
class HandoffHandler(
    context: Context,
    private val sink: Packet.Sink,
) {
    companion object {
        private const val TAG = "AndroidBridge/handoff"
    }

    private val appContext = context.applicationContext
    private var receiver: BroadcastReceiver? = null
    private val pollHandler = Handler(Looper.getMainLooper())
    private var lastSentUrl: String = ""

    private val urlPollTask = object : Runnable {
        override fun run() {
            val url = BridgeAccessibilityService.findForegroundBrowserUrl()
            if (!url.isNullOrEmpty() && url != lastSentUrl) {
                lastSentUrl = url
                sink.sendPacket(
                    Packet.build(
                        Packet.TYPE to "handoff_from_android",
                        "url" to url,
                        "source" to "android",
                    ),
                )
            }
            pollHandler.postDelayed(this, 3_000L)
        }
    }

    private val shareReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context, intent: Intent) {
            if (intent.action != Intent.ACTION_SEND) return
            val url = extractUrl(intent) ?: return
            val title = intent.getStringExtra(Intent.EXTRA_SUBJECT)
                ?: intent.getStringExtra(Intent.EXTRA_TITLE)
                ?: ""
            sendHandoff(url, title)
        }
    }

    fun register() {
        if (receiver != null) return
        val filter = IntentFilter(Intent.ACTION_SEND).apply {
            addDataScheme("http")
            addDataScheme("https")
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            appContext.registerReceiver(shareReceiver, filter, Context.RECEIVER_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            appContext.registerReceiver(shareReceiver, filter)
        }
        receiver = shareReceiver
        pollHandler.removeCallbacks(urlPollTask)
        pollHandler.postDelayed(urlPollTask, 3_000L)
        Log.i(TAG, "registered handoff receiver")
    }

    fun unregister() {
        pollHandler.removeCallbacks(urlPollTask)
        val current = receiver ?: return
        receiver = null
        try {
            appContext.unregisterReceiver(current)
        } catch (t: Throwable) {
            Log.w(TAG, "unregister: ${t.message}")
        }
    }

    fun sendHandoff(url: String, title: String = "") {
        val cleaned = url.trim()
        if (!cleaned.startsWith("http://") && !cleaned.startsWith("https://")) return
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
        if (!url.startsWith("http://") && !url.startsWith("https://")) return
        try {
            appContext.startActivity(
                Intent(Intent.ACTION_VIEW, Uri.parse(url))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            Log.i(TAG, "opened handoff from Mac: $url")
        } catch (t: Throwable) {
            Log.w(TAG, "handoff open failed: ${t.message}")
        }
    }

    private fun extractUrl(intent: Intent): String? {
        intent.dataString?.takeIf { it.startsWith("http://") || it.startsWith("https://") }?.let {
            return it
        }
        val text = intent.getStringExtra(Intent.EXTRA_TEXT) ?: return null
        val match = Regex("https?://\\S+").find(text)
        return match?.value
    }
}
