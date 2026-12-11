package com.androidbridge.ui

import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.NotificationCompat
import com.androidbridge.R
import com.androidbridge.service.BridgeService

/**
 * ClipboardSyncActivity — translucent, no-UI activity that auto-syncs the clipboard.
 *
 * Launched by BridgeAccessibilityService when a copy event is detected. Because this
 * activity is brought to the foreground (even translucently), it momentarily has window
 * focus, which satisfies Android 10–17's ClipboardService focus requirement and lets us
 * read primaryClip silently. We then forward the text to the Mac over the existing TLS
 * WebSocket and finish — typically in under 200 ms, no user tap required.
 *
 * On Android 10+, Background Activity Launch (BAL) restrictions may block
 * startActivity() from a background AccessibilityService. If launch fails, we fall
 * back to posting a heads-up notification with a "Sync Clipboard" action.
 */
class ClipboardSyncActivity : Activity() {

    companion object {
        private const val TAG = "AndroidBridge/ClipboardSync"
        private const val AUTO_FINISH_DELAY_MS = 500L
        private const val CLIPBOARD_NOTIF_CHANNEL = "com.androidbridge.clipboard_sync"
        private const val CLIPBOARD_NOTIF_ID = 9001

        fun start(context: Context) {
            val intent = Intent(context, ClipboardSyncActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_NO_ANIMATION)
            }
            try {
                context.startActivity(intent)
            } catch (e: Exception) {
                Log.w(TAG, "Background Activity Launch blocked, falling back to notification", e)
                postClipboardSyncNotification(context)
            }
        }

        private fun postClipboardSyncNotification(context: Context) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                nm.createNotificationChannel(NotificationChannel(
                    CLIPBOARD_NOTIF_CHANNEL,
                    "Clipboard Sync",
                    NotificationManager.IMPORTANCE_HIGH
                ).apply {
                    description = "Tap to sync copied clipboard text to Mac"
                    enableLights(true)
                    enableVibration(true)
                })
            }
            val syncIntent = Intent(context, ClipboardSyncActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            }
            val pending = android.app.PendingIntent.getActivity(
                context, CLIPBOARD_NOTIF_ID, syncIntent,
                android.app.PendingIntent.FLAG_UPDATE_CURRENT or android.app.PendingIntent.FLAG_IMMUTABLE
            )
            nm.notify(CLIPBOARD_NOTIF_ID, NotificationCompat.Builder(context, CLIPBOARD_NOTIF_CHANNEL)
                .setSmallIcon(R.drawable.ic_stat_bridge)
                .setContentTitle("Clipboard copy detected")
                .setContentText("Tap to sync to Mac")
                .setContentIntent(pending)
                .setAutoCancel(true)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .build())
        }
    }

    private val finishHandler = Handler(Looper.getMainLooper())
    private var finishRunnable: Runnable? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // Translucent theme means no visible UI; the activity still gains focus so
        // ClipboardManager.readPrimaryClip() is allowed by ClipboardService.
        val cm = getSystemService(Context.ClipboardService) as? ClipboardManager ?: run {
            finish()
            return
        }

        val text = cm.primaryClip
            ?.takeIf { it.itemCount > 0 }
            ?.getItemAt(0)
            ?.coerceToText(this)
            ?.toString()

        if (text?.isNotEmpty() == true && text.isNotBlank()) {
            BridgeService.instance?.let { service ->
                // Loop protection: if this clipboard text matches what we just sent
                // from phone → Mac, it's an echo (Mac echoed it back to phone), not
                // a new user copy. Skip it to prevent Mac→Phone→Mac infinite loops.
                if (service.isClipboardLoopBack(text.trim())) {
                    Log.i(TAG, "skipped loop-back clipboard echo")
                    service.clearClipboardLoopBack()
                } else if (service.isConnected()) {
                    service.clipboardSyncFromIME(text.trim())
                    Log.i(TAG, "auto-synced clipboard (${text.length} chars)")
                }
            }
        }

        // Auto-finish after a short delay so the flash is imperceptible.
        finishRunnable = Runnable { finish() }
        finishHandler.postDelayed(finishRunnable, AUTO_FINISH_DELAY_MS)

        // Delayed re-read: Android may not have committed the new clip to
        // primaryClip yet when this activity starts. Retry after 150 ms.
        val retryRunnable = Runnable {
            val retryText = cm.primaryClip
                ?.takeIf { it.itemCount > 0 }
                ?.getItemAt(0)
                ?.coerceToText(this@ClipboardSyncActivity)
                ?.toString()
            if (retryText?.isNotEmpty() == true && retryText.isNotBlank()) {
                BridgeService.instance?.let { service ->
                    if (!service.isClipboardLoopBack(retryText.trim())) {
                        service.clearClipboardLoopBack()
                        if (service.isConnected()) {
                            service.clipboardSyncFromIME(retryText.trim())
                            Log.i(TAG, "auto-synced clipboard on retry (${retryText.length} chars)")
                        }
                    }
                }
            }
        }
        finishHandler.postDelayed(retryRunnable, 150L)
    }

    override fun onDestroy() {
        finishHandler.removeCallbacks(finishRunnable)
        finishRunnable = null
        super.onDestroy()
    }
}
