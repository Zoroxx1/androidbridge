package com.androidbridge.ui

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.androidbridge.R
import com.androidbridge.features.ClipboardHandler
import com.androidbridge.service.BridgeService

/**
 * Translucent, no-UI Activity launched by BridgeAccessibilityService when a copy is detected.
 * Performs an immediate read in onCreate(), a focus read in onWindowFocusChanged(), and a
 * 150ms delayed retry to defeat the Android TYPE_VIEW_CLICKED / primaryClip race condition.
 */
class ClipboardSyncActivity : Activity() {

    companion object {
        private const val TAG = "AndroidBridge/ClipboardSync"
        private const val RETRY_DELAY_MS = 150L
        private const val FINISH_DELAY_MS = 250L
        private const val SAFETY_TIMEOUT_MS = 600L
        private const val BAL_CHANNEL_ID = "bridge_clipboard_prompt"
        private const val BAL_NOTIFICATION_ID = 4712

        fun start(context: Context) {
            val intent = Intent(context, ClipboardSyncActivity::class.java).apply {
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_CLEAR_TOP or
                        Intent.FLAG_ACTIVITY_NO_ANIMATION or
                        Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS,
                )
            }
            try {
                context.startActivity(intent)
            } catch (t: Throwable) {
                Log.w(TAG, "ClipboardSyncActivity start blocked (BAL): ${t.message}")
                postFallbackNotification(context, intent)
            }
        }

        private fun postFallbackNotification(context: Context, activityIntent: Intent) {
            try {
                val nm = context.getSystemService(NotificationManager::class.java) ?: return
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    val channel = NotificationChannel(
                        BAL_CHANNEL_ID,
                        "Clipboard Sync Prompt",
                        NotificationManager.IMPORTANCE_HIGH,
                    )
                    nm.createNotificationChannel(channel)
                }
                val pi = PendingIntent.getActivity(
                    context,
                    BAL_NOTIFICATION_ID,
                    activityIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
                val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    Notification.Builder(context, BAL_CHANNEL_ID)
                } else {
                    @Suppress("DEPRECATION")
                    Notification.Builder(context)
                }
                val notif = builder
                    .setSmallIcon(R.drawable.ic_stat_bridge)
                    .setContentTitle("Clipboard copied")
                    .setContentText("Tap to sync clipboard to Mac")
                    .setContentIntent(pi)
                    .setAutoCancel(true)
                    .build()
                nm.notify(BAL_NOTIFICATION_ID, notif)
            } catch (t: Throwable) {
                Log.w(TAG, "postFallbackNotification failed: ${t.message}")
            }
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private var focusHandled = false
    private var lastForwardedText: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)

        // Immediate read in onCreate()
        readAndForwardClipboard()

        // 150ms delayed retry for apps where Android commits primaryClip after TYPE_VIEW_CLICKED
        handler.postDelayed(
            Runnable {
                if (!isFinishing) {
                    readAndForwardClipboard()
                }
            },
            RETRY_DELAY_MS,
        )

        handler.postDelayed(
            Runnable {
                if (!isFinishing) {
                    readAndForwardClipboard()
                    finishSilently()
                }
            },
            SAFETY_TIMEOUT_MS,
        )
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && !focusHandled) {
            focusHandled = true
            readAndForwardClipboard()
            handler.postDelayed(
                Runnable {
                    readAndForwardClipboard()
                    finishSilently()
                },
                FINISH_DELAY_MS,
            )
        }
    }

    private fun readAndForwardClipboard() {
        try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
            val desc = cm.primaryClipDescription ?: return
            if (ClipboardHandler.isSensitiveClip(desc)) return
            val clip = cm.primaryClip ?: return
            if (clip.itemCount == 0) return
            val text = clip.getItemAt(0)?.coerceToText(this)?.toString()?.trim()
            if (text?.isNotEmpty() == true && text != lastForwardedText) {
                val service = BridgeService.instance ?: return
                if (service.isClipboardLoopBack(text)) {
                    Log.i(TAG, "skipped loop-back clipboard echo")
                    service.clearClipboardLoopBack()
                } else if (service.isConnected()) {
                    lastForwardedText = text
                    service.clipboardSyncFromIME(text)
                    Log.i(TAG, "auto-synced clipboard (${text.length} chars)")
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "readAndForwardClipboard failed: ${t.message}")
        }
    }

    private fun finishSilently() {
        if (!isFinishing) {
            finish()
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }
    }

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        super.onDestroy()
    }
}
