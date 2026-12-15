package com.androidbridge.features

import android.app.ActivityOptions
import android.app.Notification
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.os.Build
import android.os.Bundle
import android.os.Parcelable
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Base64
import android.util.LruCache
import android.util.Log
import com.androidbridge.service.BridgeAgentService
import com.androidbridge.service.BridgeService
import com.androidbridge.shared.BridgePrefs
import com.androidbridge.shared.Feature
import com.androidbridge.shared.Packet
import com.google.gson.JsonObject
import java.io.ByteArrayOutputStream
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

/**
 * Mirrors active and newly posted Android notifications to the paired Mac over BOTH:
 *  - TLS WebSocket (`BridgeService` / `Packet.Sink`)
 *  - USB/ADB v2 framed socket (`BridgeAgentService.broadcastRawJson`)
 *
 * Also hydrates pre-existing shade notifications on `onListenerConnected()` and
 * whenever a Mac transport authenticates (`ensureBoundAndSync`), while marking
 * initial hydration frames `"initial_sync": true` so the Mac populates its
 * Notifications window without flooding macOS Notification Center with toast banners.
 */
class NotificationHandler : NotificationListenerService() {

    companion object {
        private const val TAG = "AndroidBridge/Notif"
        private const val ICON_PX = 64
        private const val MAX_HYDRATED = 80

        private val DIALER_PACKAGES = setOf(
            "com.samsung.android.incallui",
            "com.android.dialer",
            "com.google.android.dialer",
        )

        @Volatile
        var instance: NotificationHandler? = null

        fun isAccessGranted(context: Context): Boolean {
            val flat = Settings.Secure.getString(
                context.contentResolver,
                "enabled_notification_listeners",
            ) ?: return false
            if (flat.isBlank()) return false
            val pkg = context.packageName
            return flat.split(':').any { token ->
                val cn = ComponentName.unflattenFromString(token)
                cn?.packageName == pkg || token.startsWith("$pkg/")
            }
        }

        /**
         * Returns true when OS Notification Listener access is granted AND the user has
         * not explicitly toggled Notifications OFF. Automatically seeds the preference
         * to `true` on first OS permission grant (including via Android Settings or ADB).
         */
        fun isMirroringEnabled(context: Context): Boolean {
            if (!isAccessGranted(context)) return false
            if (!BridgePrefs.hasExplicitFeature(context, Feature.NOTIFICATIONS)) {
                BridgePrefs.setFeatureEnabled(context, Feature.NOTIFICATIONS, true)
                return true
            }
            return BridgePrefs.featureEnabled(context, Feature.NOTIFICATIONS)
        }

        fun buildStatusJson(context: Context): String =
            Packet.build(
                Packet.TYPE to Packet.NOTIF_STATUS,
                "access_granted" to isAccessGranted(context),
                "enabled" to isMirroringEnabled(context),
                "listener_bound" to (instance != null),
            )

        fun broadcastStatus(context: Context) {
            val raw = buildStatusJson(context)
            instance?.sink?.sendPacket(raw) ?: BridgeService.instance?.sendRawJson(raw)
            BridgeAgentService.instance?.broadcastRawJson(raw)
        }

        fun ensureBoundAndSync(context: Context, initialSync: Boolean = true) {
            broadcastStatus(context)
            if (!isAccessGranted(context)) return
            val active = instance
            if (active != null) {
                active.syncActiveNotifications(initialSync = initialSync)
            } else {
                try {
                    requestRebind(ComponentName(context, NotificationHandler::class.java))
                } catch (t: Throwable) {
                    Log.w(TAG, "requestRebind failed: ${t.message}")
                }
            }
        }
    }

    @Volatile
    var sink: Packet.Sink? = null

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val cachedByKey = ConcurrentHashMap<String, StatusBarNotification>()
    private val iconCache = LruCache<String, String>(48)
    private val lastDialerWhenByKey = ConcurrentHashMap<String, Long>()

    private fun handleDialerNotificationPosted(sbn: StatusBarNotification) {
        val pkg = sbn.packageName ?: return
        if (!DIALER_PACKAGES.contains(pkg)) return
        val notif = sbn.notification ?: return
        val isCallNotif = notif.category == Notification.CATEGORY_CALL || sbn.isOngoing
        if (!isCallNotif) return
        val key = sbn.key ?: "$pkg:${sbn.id}"
        val showChronometer = notif.extras?.getBoolean(Notification.EXTRA_SHOW_CHRONOMETER) == true
        val prevWhen = lastDialerWhenByKey.put(key, notif.`when`)
        val advancingWhen = notif.`when` > 0L && prevWhen != null && notif.`when` > prevWhen
        BridgeService.instance?.onDialerNotificationPosted(
            key = key,
            ongoing = sbn.isOngoing,
            hasChronometer = showChronometer || advancingWhen,
        )
    }

    private fun handleDialerNotificationRemoved(sbn: StatusBarNotification) {
        val pkg = sbn.packageName ?: return
        if (!DIALER_PACKAGES.contains(pkg)) return
        val key = sbn.key ?: "$pkg:${sbn.id}"
        lastDialerWhenByKey.remove(key)
        BridgeService.instance?.onDialerNotificationRemoved(key)
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
        BridgeService.instance?.let { service ->
            // Bind sink immediately if BridgeService is already running.
            service.rebindNotifications()
        }
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        instance = this
        BridgeService.instance?.rebindNotifications()
        Log.i(TAG, "NotificationListenerService connected; hydrating active shade notifications")
        broadcastStatus(this)
        try {
            activeNotifications?.forEach { handleDialerNotificationPosted(it) }
        } catch (_: Throwable) {
        }
        syncActiveNotifications(initialSync = true)
    }

    override fun onListenerDisconnected() {
        if (instance === this) {
            instance = null
        }
        broadcastStatus(this)
        if (isAccessGranted(this)) {
            try {
                requestRebind(ComponentName(this, NotificationHandler::class.java))
            } catch (_: Throwable) {
            }
        }
        super.onListenerDisconnected()
    }

    override fun onDestroy() {
        if (instance === this) {
            instance = null
        }
        scope.cancel()
        super.onDestroy()
    }

    fun syncActiveNotifications(initialSync: Boolean = true) {
        if (!isMirroringEnabled(this)) {
            broadcastStatus(this)
            return
        }
        scope.launch {
            val snapshot: Array<StatusBarNotification> = try {
                activeNotifications ?: emptyArray()
            } catch (t: Throwable) {
                Log.w(TAG, "getActiveNotifications failed: ${t.message}")
                emptyArray()
            }
            if (snapshot.isEmpty()) return@launch

            val nonSummaryGroups = snapshot
                .filter { (it.notification.flags and Notification.FLAG_GROUP_SUMMARY) == 0 }
                .mapNotNull { it.groupKey }
                .toSet()

            // Sort oldest-first when hydrating so Mac inserts newest on top deterministically.
            val ordered = snapshot
                .sortedBy { it.postTime }
                .takeLast(MAX_HYDRATED)

            for (sbn in ordered) {
                emitNotification(
                    sbn = sbn,
                    initialSync = initialSync,
                    nonSummaryGroups = nonSummaryGroups,
                )
            }
        }
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        val current = sbn ?: return
        handleDialerNotificationPosted(current)
        if (!isMirroringEnabled(this)) return
        scope.launch {
            val nonSummaryGroups: Set<String> = try {
                (activeNotifications ?: emptyArray())
                    .filter { (it.notification.flags and Notification.FLAG_GROUP_SUMMARY) == 0 }
                    .mapNotNull { it.groupKey }
                    .toSet()
            } catch (_: Throwable) {
                emptySet()
            }
            emitNotification(
                sbn = current,
                initialSync = false,
                nonSummaryGroups = nonSummaryGroups,
            )
        }
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        val removed = sbn ?: return
        handleDialerNotificationRemoved(removed)
        val key = removed.key ?: return
        cachedByKey.remove(key)
        if (!isMirroringEnabled(this)) return
        val frame = Packet.build(
            Packet.TYPE to Packet.NOTIF_REMOVED,
            "id" to key,
        )
        dispatchEverywhere(frame)
    }

    private fun emitNotification(
        sbn: StatusBarNotification,
        initialSync: Boolean,
        nonSummaryGroups: Set<String>,
    ) {
        if (sbn.packageName == packageName) return
        if (sbn.isOngoing) return

        val notification = sbn.notification ?: return
        val isSummary = (notification.flags and Notification.FLAG_GROUP_SUMMARY) != 0
        if (isSummary && sbn.groupKey != null && nonSummaryGroups.contains(sbn.groupKey)) {
            return
        }

        val extras = notification.extras ?: Bundle.EMPTY
        val title = extractTitle(extras)
        val body = extractBody(extras)
        if (title.isEmpty() && body.isEmpty()) return

        val key = sbn.key ?: "${sbn.packageName}:${sbn.id}:${sbn.postTime}"
        cachedByKey[key] = sbn

        val appLabel = resolveAppLabel(sbn.packageName)
        val iconB64 = resolveAppIconBase64(sbn.packageName)
        val actionTitles = mutableListOf<String>()
        var hasReply = false

        notification.actions?.forEach { action ->
            val label = action.title?.toString()?.trim().orEmpty()
            val remoteInputs = action.remoteInputs
            if (!remoteInputs.isNullOrEmpty()) {
                hasReply = true
            }
            if (label.isNotEmpty() && actionTitles.size < 4) {
                actionTitles.add(label)
            }
        }

        val frame = Packet.build(
            Packet.TYPE to Packet.NOTIFICATION,
            "id" to key,
            "app" to appLabel,
            "packageName" to sbn.packageName,
            "title" to title,
            "body" to body,
            "appIcon" to iconB64,
            "actions" to actionTitles,
            "has_reply" to hasReply,
            "initial_sync" to initialSync,
            "timestamp" to (if (sbn.postTime > 0L) sbn.postTime else System.currentTimeMillis()),
        )
        dispatchEverywhere(frame)
    }

    private fun dispatchEverywhere(rawJson: String) {
        val sentWs = sink
        if (sentWs != null) {
            sentWs.sendPacket(rawJson)
        } else {
            BridgeService.instance?.sendRawJson(rawJson)
        }
        BridgeAgentService.instance?.broadcastRawJson(rawJson)
    }

    fun handlePacket(json: JsonObject) {
        when (Packet.type(json)) {
            Packet.SYNC_NOTIFICATIONS -> syncActiveNotifications(initialSync = true)
            Packet.NOTIF_REMOVED -> {
                val id = Packet.string(json, "id")
                if (id.isNotEmpty()) performAction(id, "dismiss", "")
            }
            Packet.NOTIF_ACTION -> {
                val id = Packet.string(json, "id")
                val action = Packet.string(json, "action")
                val replyText = Packet.string(json, "reply_text")
                    .ifEmpty { Packet.string(json, "text") }
                performAction(id, action, replyText)
            }
        }
    }

    fun performAction(id: String, action: String, replyText: String = "") {
        if (action == "dismiss_all") {
            try {
                val keys = cachedByKey.keys().toList()
                keys.forEach { cancelNotification(it) }
                cachedByKey.clear()
            } catch (t: Throwable) {
                Log.w(TAG, "dismiss_all failed: ${t.message}")
            }
            return
        }

        if (id.isEmpty()) return

        if (action.equals("dismiss", ignoreCase = true) || action.equals("mark_read", ignoreCase = true) && lookupSbn(id)?.notification?.actions.isNullOrEmpty()) {
            cachedByKey.remove(id)
            try {
                cancelNotification(id)
            } catch (t: Throwable) {
                Log.w(TAG, "cancelNotification($id) failed: ${t.message}")
            }
            return
        }

        val sbn = lookupSbn(id) ?: return
        val notif = sbn.notification ?: return

        if (action.equals("open", ignoreCase = true)) {
            val pi = notif.contentIntent ?: return
            sendPendingIntentSafely(pi, null)
            return
        }

        if (action.equals("reply", ignoreCase = true) && replyText.isNotBlank()) {
            val replyAction = notif.actions?.firstOrNull { !it.remoteInputs.isNullOrEmpty() } ?: return
            val fillIntent = Intent()
            val bundle = Bundle()
            for (ri in replyAction.remoteInputs.orEmpty()) {
                bundle.putCharSequence(ri.resultKey, replyText)
            }
            RemoteInput.addResultsToIntent(replyAction.remoteInputs, fillIntent, bundle)
            sendPendingIntentSafely(replyAction.actionIntent, fillIntent)
            return
        }

        val matched = notif.actions?.firstOrNull { act ->
            val label = act.title?.toString()?.trim().orEmpty()
            label.equals(action, ignoreCase = true) ||
                (action.equals("mark_read", ignoreCase = true) && label.contains("read", ignoreCase = true))
        }
        if (matched?.actionIntent != null) {
            sendPendingIntentSafely(matched.actionIntent, null)
            if (action.equals("mark_read", ignoreCase = true)) {
                try {
                    cancelNotification(id)
                } catch (_: Throwable) {
                }
            }
        } else if (action.equals("mark_read", ignoreCase = true)) {
            try {
                cancelNotification(id)
            } catch (_: Throwable) {
            }
        }
    }

    private fun lookupSbn(key: String): StatusBarNotification? {
        cachedByKey[key]?.let { return it }
        return try {
            activeNotifications?.firstOrNull { it.key == key }?.also { cachedByKey[key] = it }
        } catch (_: Throwable) {
            null
        }
    }

    private fun sendPendingIntentSafely(pi: PendingIntent, fillIn: Intent?) {
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                val opts = ActivityOptions.makeBasic()
                    .setPendingIntentBackgroundActivityStartMode(
                        ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED,
                    )
                    .toBundle()
                pi.send(this, 0, fillIn, null, null, null, opts)
            } else {
                pi.send(this, 0, fillIn)
            }
        } catch (t: Throwable) {
            Log.w(TAG, "PendingIntent send failed: ${t.message}")
        }
    }

    private fun extractTitle(extras: Bundle): String {
        val conv = extras.getCharSequence(Notification.EXTRA_CONVERSATION_TITLE)?.toString()?.trim().orEmpty()
        val std = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString()?.trim().orEmpty()
        val big = extras.getCharSequence(Notification.EXTRA_TITLE_BIG)?.toString()?.trim().orEmpty()
        return when {
            conv.isNotEmpty() && std.isNotEmpty() && conv != std -> "$conv · $std"
            std.isNotEmpty() -> std
            big.isNotEmpty() -> big
            else -> conv
        }
    }

    private fun extractBody(extras: Bundle): String {
        extractLatestMessagingLine(extras)?.takeIf { it.isNotBlank() }?.let { return it }

        val big = extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString()?.trim().orEmpty()
        if (big.isNotEmpty()) return big

        val text = extras.getCharSequence(Notification.EXTRA_TEXT)?.toString()?.trim().orEmpty()
        if (text.isNotEmpty()) return text

        val lines = extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)
            ?.mapNotNull { it?.toString()?.trim()?.takeIf(String::isNotEmpty) }
            .orEmpty()
        if (lines.isNotEmpty()) return lines.joinToString("\n")

        val summary = extras.getCharSequence(Notification.EXTRA_SUMMARY_TEXT)?.toString()?.trim().orEmpty()
        if (summary.isNotEmpty()) return summary

        return extras.getCharSequence(Notification.EXTRA_SUB_TEXT)?.toString()?.trim().orEmpty()
    }

    private fun extractLatestMessagingLine(extras: Bundle): String? {
        val raw: Array<Parcelable> = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                extras.getParcelableArray(Notification.EXTRA_MESSAGES, Parcelable::class.java)
            } else {
                @Suppress("DEPRECATION")
                extras.getParcelableArray(Notification.EXTRA_MESSAGES)
            }
        } catch (_: Throwable) {
            null
        } ?: return null

        val lastBundle = raw.lastOrNull() as? Bundle ?: return null
        val text = lastBundle.getCharSequence("text")?.toString()?.trim().orEmpty()
        if (text.isEmpty()) return null
        val sender = lastBundle.getCharSequence("sender")?.toString()?.trim().orEmpty()
        return if (sender.isNotEmpty()) "$sender: $text" else text
    }

    private fun resolveAppLabel(pkg: String): String = try {
        val info = packageManager.getApplicationInfo(pkg, 0)
        packageManager.getApplicationLabel(info).toString()
    } catch (_: Throwable) {
        pkg.substringAfterLast('.')
    }

    private fun resolveAppIconBase64(pkg: String): String {
        iconCache.get(pkg)?.let { return it }
        return try {
            val drawable = packageManager.getApplicationIcon(pkg)
            val bmp = drawableToBitmap(drawable, ICON_PX)
            val out = ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.PNG, 90, out)
            val encoded = Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
            iconCache.put(pkg, encoded)
            encoded
        } catch (_: Throwable) {
            ""
        }
    }

    private fun drawableToBitmap(drawable: Drawable, sizePx: Int): Bitmap {
        if (drawable is BitmapDrawable && drawable.bitmap != null) {
            return Bitmap.createScaledBitmap(drawable.bitmap, sizePx, sizePx, true)
        }
        val bitmap = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        drawable.setBounds(0, 0, sizePx, sizePx)
        drawable.draw(canvas)
        return bitmap
    }
}
