package com.androidbridge.service

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import com.androidbridge.features.ClipboardHandler

/**
 * Touch injection (tap + 300ms swipe), key event handling, debounced background
 * clipboard capture (300ms focus debounce), and file-icon coordinate lookup.
 */
class BridgeAccessibilityService : AccessibilityService() {

    companion object {
        private const val TAG = "AndroidBridge/input"
        private const val FOCUS_DEBOUNCE_MS = 300L

        @Volatile
        var instance: BridgeAccessibilityService? = null

        fun isAvailable(): Boolean = instance != null

        fun tap(x: Float, y: Float): Boolean {
            val service = instance ?: return false
            return service.dispatchTap(x, y)
        }

        fun swipe(x1: Float, y1: Float, x2: Float, y2: Float): Boolean {
            val service = instance ?: return false
            return service.dispatchSwipe(x1, y1, x2, y2)
        }

        fun sendKey(cgKeyCode: Int, text: String = ""): Boolean {
            val service = instance ?: return false
            return service.dispatchKey(cgKeyCode, text)
        }

        fun findFileLabelAt(x: Float, y: Float): String? {
            val service = instance ?: return null
            return service.inspectNodeAt(x, y)
        }

        fun findLabelsInBox(x1: Float, y1: Float, x2: Float, y2: Float, dexMode: Boolean): List<String> {
            val service = instance ?: return emptyList()
            return service.inspectNodesInBox(x1, y1, x2, y2, dexMode)
        }

        fun findForegroundBrowserUrl(): String? {
            val service = instance ?: return null
            return service.extractBrowserUrl()
        }
    }

    private var lastFocusEvent = 0L

    override fun onServiceConnected() {
        instance = this
        serviceInfo = serviceInfo?.apply {
            flags = flags or android.accessibilityservice.AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS
            eventTypes = eventTypes or
                AccessibilityEvent.TYPE_VIEW_FOCUSED or
                AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED or
                AccessibilityEvent.TYPE_VIEW_CLICKED or
                AccessibilityEvent.TYPE_VIEW_TEXT_SELECTION_CHANGED or
                AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED
        }
        Log.i(TAG, "accessibility service connected")
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        val type = event.eventType
        val isCopyTrigger = type == AccessibilityEvent.TYPE_VIEW_CLICKED ||
            type == AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED
        val isFocusOrWindow = type == AccessibilityEvent.TYPE_VIEW_FOCUSED ||
            type == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED

        if (isCopyTrigger || isFocusOrWindow) {
            val now = System.currentTimeMillis()
            if (!isCopyTrigger && now - lastFocusEvent < FOCUS_DEBOUNCE_MS) return
            lastFocusEvent = now
            tryReadAndForwardClipboard()
        }
    }

    private fun tryReadAndForwardClipboard() {
        try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            val text = cm.primaryClip?.takeIf { it.itemCount > 0 }
                ?.getItemAt(0)?.coerceToText(this)?.toString()
            if (!text.isNullOrEmpty()) {
                ClipboardHandler.instance?.onBackgroundClip(text)
            }
        } catch (_: Throwable) {
        }
    }

    override fun onInterrupt() = Unit

    private fun dispatchTap(x: Float, y: Float): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return false
        val metrics = resources.displayMetrics
        val px = x.coerceIn(0f, 1f) * metrics.widthPixels
        val py = y.coerceIn(0f, 1f) * metrics.heightPixels

        val path = Path().apply { moveTo(px, py) }
        val gesture = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(path, 0, 60))
            .build()

        return try {
            dispatchGesture(gesture, null, null)
        } catch (t: Throwable) {
            Log.w(TAG, "tap gesture rejected: ${t.message}")
            false
        }
    }

    private fun dispatchSwipe(x1: Float, y1: Float, x2: Float, y2: Float): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return false
        val metrics = resources.displayMetrics
        val startX = x1.coerceIn(0f, 1f) * metrics.widthPixels
        val startY = y1.coerceIn(0f, 1f) * metrics.heightPixels
        val endX = x2.coerceIn(0f, 1f) * metrics.widthPixels
        val endY = y2.coerceIn(0f, 1f) * metrics.heightPixels

        val path = Path().apply {
            moveTo(startX, startY)
            lineTo(endX, endY)
        }
        val gesture = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(path, 0, 300))
            .build()

        return try {
            dispatchGesture(gesture, null, null)
        } catch (t: Throwable) {
            Log.w(TAG, "swipe gesture rejected: ${t.message}")
            false
        }
    }

    /** Maps common macOS virtual key codes to Android global actions or text edits. */
    private fun dispatchKey(cgKeyCode: Int, text: String): Boolean {
        return when (cgKeyCode) {
            53 -> performGlobalAction(GLOBAL_ACTION_BACK) // Escape -> Back
            115 -> performGlobalAction(GLOBAL_ACTION_HOME) // Home -> Home
            36, 76 -> { // Return / Enter
                val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
                val ok = focused?.performAction(AccessibilityNodeInfo.ACTION_CLICK) ?: false
                @Suppress("DEPRECATION")
                focused?.recycle()
                ok
            }
            51 -> { // Backspace
                val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return false
                val current = focused.text?.toString() ?: ""
                val ok = if (current.isNotEmpty()) {
                    val args = Bundle().apply {
                        putCharSequence(
                            AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                            current.dropLast(1),
                        )
                    }
                    focused.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
                } else {
                    false
                }
                @Suppress("DEPRECATION")
                focused.recycle()
                ok
            }
            else -> {
                if (text.isEmpty()) return false
                val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return false
                val current = focused.text?.toString() ?: ""
                val args = Bundle().apply {
                    putCharSequence(
                        AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                        current + text,
                    )
                }
                val ok = focused.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
                @Suppress("DEPRECATION")
                focused.recycle()
                ok
            }
        }
    }

    private fun inspectNodeAt(x: Float, y: Float): String? {
        val root = rootInActiveWindow ?: return null
        val metrics = resources.displayMetrics
        val px = (x.coerceIn(0f, 1f) * metrics.widthPixels).toInt()
        val py = (y.coerceIn(0f, 1f) * metrics.heightPixels).toInt()
        var bestMatch: String? = null
        var bestArea = Int.MAX_VALUE

        fun walk(node: AccessibilityNodeInfo) {
            val rect = Rect()
            node.getBoundsInScreen(rect)
            if (rect.contains(px, py)) {
                val label = node.text?.toString()?.trim()?.takeIf { it.isNotEmpty() }
                    ?: node.contentDescription?.toString()?.trim()?.takeIf { it.isNotEmpty() }
                val area = rect.width() * rect.height()
                if (label != null && area in 1 until bestArea) {
                    bestArea = area
                    bestMatch = label
                }
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                walk(child)
                @Suppress("DEPRECATION")
                child.recycle()
            }
        }

        try {
            walk(root)
        } finally {
            @Suppress("DEPRECATION")
            root.recycle()
        }
        return bestMatch
    }

    /**
     * Collects all visible text/contentDescription labels whose bounds intersect the
     * normalized selection box [x1,y1..x2,y2]. On API 30+, inspects windowsOnAllDisplays
     * so DeX virtual displays are supported alongside the primary phone screen.
     */
    private fun inspectNodesInBox(x1: Float, y1: Float, x2: Float, y2: Float, dexMode: Boolean): List<String> {
        val roots = mutableListOf<AccessibilityNodeInfo>()
        var displayW = resources.displayMetrics.widthPixels
        var displayH = resources.displayMetrics.heightPixels

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                val allDisplays = windowsOnAllDisplays
                val dm = getSystemService(android.hardware.display.DisplayManager::class.java)
                var chosenDisplayId = android.view.Display.DEFAULT_DISPLAY
                if (dexMode) {
                    for (i in 0 until allDisplays.size()) {
                        val did = allDisplays.keyAt(i)
                        if (did != android.view.Display.DEFAULT_DISPLAY) {
                            chosenDisplayId = did
                        }
                    }
                }
                dm?.getDisplay(chosenDisplayId)?.let { disp ->
                    val outMetrics = android.util.DisplayMetrics()
                    @Suppress("DEPRECATION")
                    disp.getRealMetrics(outMetrics)
                    if (outMetrics.widthPixels > 0 && outMetrics.heightPixels > 0) {
                        displayW = outMetrics.widthPixels
                        displayH = outMetrics.heightPixels
                    }
                }
                val winList = allDisplays.get(chosenDisplayId)
                if (winList != null) {
                    for (win in winList) {
                        win.root?.let { roots.add(it) }
                    }
                }
            } catch (_: Throwable) {
            }
        }
        if (roots.isEmpty()) {
            rootInActiveWindow?.let { roots.add(it) }
        }
        if (roots.isEmpty()) return emptyList()

        val minX = minOf(x1, x2).coerceIn(0f, 1f)
        val maxX = maxOf(x1, x2).coerceIn(0f, 1f)
        val minY = minOf(y1, y2).coerceIn(0f, 1f)
        val maxY = maxOf(y1, y2).coerceIn(0f, 1f)

        val pad = if ((maxX - minX) < 0.02f && (maxY - minY) < 0.02f) 28 else 4
        val selRect = Rect(
            (minX * displayW).toInt() - pad,
            (minY * displayH).toInt() - pad,
            (maxX * displayW).toInt() + pad,
            (maxY * displayH).toInt() + pad,
        )

        val results = LinkedHashSet<String>()

        fun walk(node: AccessibilityNodeInfo) {
            val rect = Rect()
            node.getBoundsInScreen(rect)
            if (Rect.intersects(rect, selRect)) {
                val text = node.text?.toString()?.trim()
                val desc = node.contentDescription?.toString()?.trim()
                if (!text.isNullOrEmpty() && text.length <= 200) {
                    results.add(text)
                }
                if (!desc.isNullOrEmpty() && desc.length <= 200) {
                    results.add(desc)
                }
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                walk(child)
                @Suppress("DEPRECATION")
                child.recycle()
            }
        }

        for (root in roots) {
            try {
                walk(root)
            } finally {
                @Suppress("DEPRECATION")
                root.recycle()
            }
        }
        return results.toList()
    }


    private val browserPackages = setOf(
        "com.android.chrome",
        "com.sec.android.app.sbrowser",
        "org.mozilla.firefox",
        "com.microsoft.emmx",
        "com.brave.browser",
        "com.opera.browser",
    )

    private fun extractBrowserUrl(): String? {
        val root = rootInActiveWindow ?: return null
        val pkg = root.packageName?.toString() ?: ""
        if (pkg !in browserPackages) {
            @Suppress("DEPRECATION")
            root.recycle()
            return null
        }
        var foundUrl: String? = null

        fun walk(node: AccessibilityNodeInfo) {
            if (foundUrl != null) return
            val viewId = node.viewIdResourceName ?: ""
            val txt = node.text?.toString()?.trim() ?: ""
            if ((viewId.contains("url_bar") || viewId.contains("location_bar") || viewId.contains("url")) && txt.isNotEmpty()) {
                if (txt.startsWith("http://") || txt.startsWith("https://")) {
                    foundUrl = txt
                    return
                } else if (txt.contains(".") && !txt.contains(" ")) {
                    foundUrl = "https://$txt"
                    return
                }
            }
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                walk(child)
                @Suppress("DEPRECATION")
                child.recycle()
            }
        }

        try {
            walk(root)
        } finally {
            @Suppress("DEPRECATION")
            root.recycle()
        }
        return foundUrl
    }

    fun openSettings(context: Context) {
        context.startActivity(
            Intent(android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        )
    }
}
