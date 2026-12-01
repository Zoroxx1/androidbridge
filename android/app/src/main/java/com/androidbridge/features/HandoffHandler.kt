package com.androidbridge.features

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.util.Log
import com.androidbridge.shared.Packet
import com.google.gson.JsonObject

/**
 * Handoff — Android side (explicit share-only, zero background browser polling or exported receiver).
 */
class HandoffHandler(
    context: Context,
    private val sink: Packet.Sink,
) {
    companion object {
        private const val TAG = "AndroidBridge/handoff"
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
        try {
            appContext.startActivity(
                Intent(Intent.ACTION_VIEW, parsed)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            Log.i(TAG, "opened handoff from Mac: $url")
        } catch (t: Throwable) {
            Log.w(TAG, "handoff open failed: ${t.message}")
        }
    }
}
