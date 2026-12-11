package com.androidbridge.ui

import android.app.Activity
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import com.androidbridge.features.ClipboardHandler
import com.androidbridge.service.BridgeService

/**
 * Translucent, no-UI Activity launched by BridgeAccessibilityService when a copy is detected.
 * Performs an immediate read in onCreate(), a focus read in onWindowFocusChanged(), and a
 * 150ms delayed retry to defeat the Android TYPE_VIEW_CLICKED / primaryClip race condition.
 */
class ClipboardSyncActivity : Activity() {

    companion object {
        private const val RETRY_DELAY_MS = 150L
        private const val FINISH_DELAY_MS = 250L
        private const val SAFETY_TIMEOUT_MS = 600L

        fun start(context: Context) {
            val intent = Intent(context, ClipboardSyncActivity::class.java).apply {
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_NO_ANIMATION or
                        Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS,
                )
            }
            context.startActivity(intent)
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
            val text = clip.getItemAt(0)?.coerceToText(this)?.toString()
            if (text?.isNotEmpty() == true && text != lastForwardedText) {
                val service = BridgeService.instance
                if (service != null && service.isConnected() && !service.isClipboardLoopBack(text)) {
                    lastForwardedText = text
                    service.clipboardSyncFromIME(text)
                }
            }
        } catch (_: Throwable) {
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
