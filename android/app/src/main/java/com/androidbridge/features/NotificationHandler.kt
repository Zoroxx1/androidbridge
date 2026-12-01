package com.androidbridge.features

import android.app.Notification
import android.app.RemoteInput
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.os.Bundle
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Base64
import android.util.Log
import com.androidbridge.service.BridgeService
import com.androidbridge.shared.BridgePrefs
import com.androidbridge.shared.Feature
import com.androidbridge.shared.Packet
import com.google.gson.JsonObject
import java.io.ByteArrayOutputStream

/**
 * Notification mirroring — Android side.
 *
 * This IS the NotificationListenerService declared in the manifest; the system binds
 * it once the user flips the Notifications toggle and grants notification access.
 *
 * Every posted notification leaves as
 *   {"type":"notification","app":"WhatsApp","appIcon":"<base64 64x64 PNG>",
 *    "title":"Ravi","body":"Hey bro","id":"notif_123","actions":["Reply"]}
 * with `actions` as a real JSON array — the Mac iterates it to build its buttons.
 * Removals leave as {"type":"notif_removed","id":"notif_123"}.
 *
 * Inbound:
 *   {"type":"notif_action"}  replays the action on the live notification
 *   {"type":"notif_removed"} cancels it on the phone, so dismissing on the Mac
 *                            dismisses on Android (bidirectional, both ways).
 */
class NotificationHandler : NotificationListenerService() {

    companion object {
        private const val TAG = "AndroidBridge/notif"
        private const val ICON_SIZE = 64

        /** Bound instance so the packet router can reach the service. */
        @Volatile
        var instance: NotificationHandler? = null
    }

    /** Sink installed by BridgeService; looked up dynamically when late-bound. */
    @Volatile
    var sink: Packet.Sink? = null

    private val enabled: () -> Boolean = {
        BridgePrefs.featureEnabled(applicationContext, Feature.NOTIFICATIONS)
    }

    /**
     * The listener can connect before or after BridgeService starts, so the sink is
     * resolved lazily instead of being captured once.
     */
    private fun channel(): Packet.Sink? {
        sink?.let { return it }
        BridgeService.instance?.packetSink()?.let {
            sink = it
            return it
        }
        return null
    }

    override fun onListenerConnected() {
        instance = this
        Log.i(TAG, "listener connected")
        // Replay anything already on the status bar so the Mac starts in sync.
        activeNotifications?.forEach { post(it) }
    }

    override fun onListenerDisconnected() {
        if (instance === this) instance = null
        Log.i(TAG, "listener disconnected")
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null || !enabled()) return
        post(sbn)
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        if (sbn == null) return
        channel()?.sendPacket(
            Packet.build(
                Packet.TYPE to Packet.NOTIF_REMOVED,
                "id" to sbn.key,
            ),
        )
    }

    private fun post(sbn: StatusBarNotification) {
        val channel = channel() ?: return
        // 1. Skip notifications from AndroidBridge itself to prevent loops.
        if (sbn.packageName == "com.androidbridge" || sbn.packageName == packageName) return

        val notification = sbn.notification ?: return
        // 2. Skip ongoing/persistent live notifications (battery monitors, media progress, etc.).
        if ((notification.flags and Notification.FLAG_ONGOING_EVENT) != 0) return

        // 3. Skip group summary notifications.
        if ((notification.flags and Notification.FLAG_GROUP_SUMMARY) != 0) return

        val extras = notification.extras
        val title = extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString()
            ?: extras?.getCharSequence(Notification.EXTRA_SUB_TEXT)?.toString()
            ?: ""
        val body = extras?.getCharSequence(Notification.EXTRA_TEXT)?.toString() ?: ""

        // 4. Skip notifications with no title AND no body.
        if (title.isBlank() && body.isBlank()) return

        val actions = notification.actions
            ?.mapNotNull { it.title?.toString() }
            ?.filter { it.isNotBlank() }
            ?.take(4)
            ?: emptyList()

        // 5. Send full notification detail including timestamp and packageName.
        val label = appLabel(sbn.packageName)
        channel.sendPacket(
            Packet.build(
                Packet.TYPE to Packet.NOTIFICATION,
                "app" to label,
                "appIcon" to iconBase64(sbn),
                "title" to title,
                "body" to body,
                "id" to sbn.key,
                "actions" to actions,
                "timestamp" to sbn.postTime,
                "packageName" to sbn.packageName,
            ),
        )
        BridgeService.instance?.recordActivity("Last notification: $label")
    }

    /** Handles every inbound frame addressed to this feature. */
    fun handlePacket(json: JsonObject) {
        when (Packet.type(json)) {
            Packet.NOTIF_ACTION -> {
                val actionTitle = Packet.string(json, "action")
                if (actionTitle.equals("dismiss", ignoreCase = true)) {
                    val key = Packet.string(json, "id")
                    if (key.isNotEmpty()) {
                        try {
                            cancelNotification(key)
                            Log.i(TAG, "dismissed $key from Mac")
                        } catch (t: Throwable) {
                            Log.w(TAG, "dismiss failed: ${t.message}")
                        }
                    }
                } else {
                    replayAction(json)
                }
            }
            Packet.NOTIF_REMOVED -> {
                val key = Packet.string(json, "id")
                if (key.isNotEmpty()) {
                    try {
                        cancelNotification(key)
                        Log.i(TAG, "cancelled $key from Mac")
                    } catch (t: Throwable) {
                        Log.w(TAG, "cancel failed: ${t.message}")
                    }
                }
            }
        }
    }

    /** Executes an action the user clicked on the Mac, e.g. Reply with typed text. */
    private fun replayAction(json: JsonObject) {
        val key = Packet.string(json, "id")
        val actionTitle = Packet.string(json, "action")
        val text = Packet.string(json, "text")
        val sbn = activeNotifications?.firstOrNull { it.key == key } ?: return
        val notification = sbn.notification ?: return

        val action = notification.actions?.firstOrNull {
            it.title?.toString()?.equals(actionTitle, ignoreCase = true) == true
        } ?: return

        // Remote-input results ride on a fill-in Intent that the action's
        // PendingIntent merges in — that is how a typed reply reaches the app.
        val fillInIntent = Intent()
        val reply = action.remoteInputs?.firstOrNull()
        if (reply != null && text.isNotEmpty()) {
            val results = Bundle().apply { putCharSequence(reply.resultKey, text) }
            RemoteInput.addResultsToIntent(arrayOf(reply), fillInIntent, results)
        }

        try {
            action.actionIntent?.send(applicationContext, 0, fillInIntent)
            // Replying or marking read implies the notification was handled.
            cancelNotification(key)
            Log.i(TAG, "replayed $actionTitle on $key")
        } catch (t: Throwable) {
            Log.w(TAG, "action failed: ${t.message}")
        }
    }

    /** Package label, e.g. "com.whatsapp" -> "WhatsApp". */
    private fun appLabel(packageName: String): String = try {
        val manager = packageManager
        manager.getApplicationLabel(manager.getApplicationInfo(packageName, 0)).toString()
    } catch (t: Throwable) {
        packageName.substringAfterLast('.')
    }

    /** App icon scaled to 64×64 and encoded as a base64 PNG. */
    private fun iconBase64(sbn: StatusBarNotification): String = try {
        val drawable = packageManager.getApplicationIcon(sbn.packageName)
        val bitmap = drawableToBitmap(drawable)
        val scaled = Bitmap.createScaledBitmap(bitmap, ICON_SIZE, ICON_SIZE, true)
        val out = ByteArrayOutputStream()
        scaled.compress(Bitmap.CompressFormat.PNG, 90, out)
        if (scaled !== bitmap) bitmap.recycle()
        scaled.recycle()
        Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
    } catch (t: Throwable) {
        ""
    }

    private fun drawableToBitmap(drawable: Drawable): Bitmap {
        if (drawable is BitmapDrawable && drawable.bitmap != null) return drawable.bitmap
        val width = drawable.intrinsicWidth.takeIf { it > 0 } ?: 96
        val height = drawable.intrinsicHeight.takeIf { it > 0 } ?: 96
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        drawable.setBounds(0, 0, canvas.width, canvas.height)
        drawable.draw(canvas)
        return bitmap
    }

    /** Component the settings screen opens for the notification-access grant. */
    fun accessComponent(): ComponentName =
        ComponentName(this, NotificationHandler::class.java)
}
