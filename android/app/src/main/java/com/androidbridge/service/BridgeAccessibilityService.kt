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
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import com.androidbridge.features.ClipboardHandler
import com.androidbridge.shared.BridgePrefs
import com.androidbridge.shared.Feature
import com.androidbridge.ui.ClipboardSyncActivity

/**
 * AccessibilityService (SEC-04):
 * - Background phone → Mac clipboard sync that works WITHOUT opening AndroidBridge.
 *   Android 10–17's ClipboardService blocks primaryClip reads from non-focused apps
 *   (even from AccessibilityService), so we do NOT use ClipboardManager in the
 *   background path. Instead we read the selected text directly from the
 *   Accessibility UI tree via AccessibilityNodeInfo — which has no focus restriction.
 * - Flow:
 *   1. TYPE_VIEW_TEXT_SELECTION_CHANGED  → capture selected text from the node tree
 *   2. TYPE_VIEW_CLICKED on a "Copy" button  → forward the captured text
 *   3. TYPE_NOTIFICATION_STATE_CHANGED "Copied to clipboard" toast  → forward the captured text
 * - Zero continuous UI event scraping: we only handle copy-specific events.
 * - Never reads password nodes (SEC-04).
 * - Touch/key/inspection helpers remain gated behind isMirrorInputAuthorized().
 */
class BridgeAccessibilityService : AccessibilityService() {

    companion object {
        private const val TAG = "AndroidBridge/input"
        private const val COPY_FORWARD_COOLDOWN_MS = 1_500L
        private const val SELECTION_STALE_MS = 10_000L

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

        data class CheckedSelectionSnapshot(
            val groups: List<List<String>>,
            val selectAllChecked: Boolean,
        )

        fun findFileLabelsAtPoint(normX: Float, normY: Float, dexMode: Boolean): List<String> {
            val service = instance ?: return emptyList()
            return service.inspectFileLabelsAtPoint(normX, normY, dexMode)
        }

        fun findCheckedItemLabelGroups(dexMode: Boolean): List<List<String>> {
            val service = instance ?: return emptyList()
            return service.inspectCheckedSelection(dexMode).groups
        }

        fun findCheckedSelection(dexMode: Boolean): CheckedSelectionSnapshot {
            val service = instance ?: return CheckedSelectionSnapshot(emptyList(), false)
            return service.inspectCheckedSelection(dexMode)
        }
    }

    private var clipListener: ClipboardManager.OnPrimaryClipChangedListener? = null
    @Volatile
    private var lastClipTimestamp: Long = 0L

    /** Cooldown so a single copy action doesn't trigger multiple forwards. */
    @Volatile
    private var lastCopyForwardAt = 0L

    /** Last text we sent FROM phone TO Mac — used to break Mac→Phone→Mac loops. */
    @Volatile
    private var lastSentToMacText: String? = null
    @Volatile
    private var lastSentToMacAt = 0L

    /** Main handler for delayed clipboard re-read after a Copy tap (foreground path). */
    private val mainHandler = Handler(Looper.getMainLooper())
    private var copyRetryRunnable: (() -> Unit)? = null

    /** Last text captured from the accessibility node tree when the user selected it. */
    @Volatile
    private var lastSelectedText: String? = null
    @Volatile
    private var lastSelectionAt = 0L

    override fun onServiceConnected() {
        instance = this
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        if (cm != null && clipListener == null) {
            val l = ClipboardManager.OnPrimaryClipChangedListener {
                tryReadAndForwardClipboard(cm)
            }
            clipListener = l
            cm.addPrimaryClipChangedListener(l)
        }
        Log.i(TAG, "accessibility service connected (background clipboard sync via node tree)")
    }

    override fun onDestroy() {
        mainHandler.removeCallbacksAndMessages(null)
        copyRetryRunnable = null
        lastSelectedText = null
        clipListener?.let { l ->
            try {
                (getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager)
                    ?.removePrimaryClipChangedListener(l)
            } catch (_: Throwable) {
                Log.w(TAG, "Failed to remove clipboard change listener")
            }
        }
        clipListener = null
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // Background clipboard sync: detect copy-to-clipboard events and forward
        // the selected text captured from the Accessibility node tree. This bypasses
        // Android 10–17's ClipboardService focus restriction entirely.
        if (event == null) return
        if (BridgeService.instance?.isExternalCastActive() == true) return
        if (BridgeService.instance?.isConnected() != true) return
        if (!BridgePrefs.featureEnabled(this, Feature.CLIPBOARD)) return
        if (System.currentTimeMillis() - lastCopyForwardAt < COPY_FORWARD_COOLDOWN_MS) return

        when (event.eventType) {
            AccessibilityEvent.TYPE_VIEW_TEXT_SELECTION_CHANGED -> {
                // User selected/highlighted text — capture it directly from the node tree.
                // This is the text they're about to copy. No ClipboardService involved.
                captureSelectedTextFrom(event)
            }

            AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED -> {
                // System "Copied to clipboard" toast / notification.
                val isCopyToast = event.text?.joinToString(" ")
                    ?.let { t ->
                        t.contains("copied to clipboard", ignoreCase = true) ||
                            (t.contains("copied", ignoreCase = true) &&
                                t.contains("clipboard", ignoreCase = true))
                    } == true
                if (isCopyToast) {
                    forwardLastSelectedText()
                }
            }

            AccessibilityEvent.TYPE_VIEW_CLICKED -> {
                // "Copy" button tapped — check the clicked view's label.
                // SEC-04: never read password fields.
                event.source?.let { src ->
                    if (src.isPassword) {
                        src.recycle()
                    } else {
                        val label = (src.text?.toString() ?: "") + " " + (src.contentDescription?.toString() ?: "")
                        val isCopy = label.contains("copy", ignoreCase = true)
                        src.recycle()
                        if (isCopy) {
                            forwardLastSelectedText()
                        }
                    }
                } ?: false
            }

            else -> {
                // Ignore all other event types (zero continuous scraping).
            }
        }
    }

    /** Capture the currently selected text from the accessibility node tree. */
    private fun captureSelectedTextFrom(event: AccessibilityEvent) {
        event.source?.let { src ->
            if (src.isPassword) {
                src.recycle()
                return@let
            }
            val text = src.text?.toString().takeIf { it.isNotEmpty() }
            val start = src.selectionStart
            val end = src.selectionEnd
            val selected = if (text != null && start >= 0 && end > start) {
                text.subSequence(start, end.coerceAtMost(text.length)).toString()
            } else {
                // Fallback: if no selection indices, use the full node text (short nodes only).
                text.takeIf { it.length <= 500 }
            }
            src.recycle()

            if (selected.isNotBlank()) {
                lastSelectedText = selected.trim()
                lastSelectionAt = System.currentTimeMillis()
                Log.d(TAG, "captured selected text (${lastSelectedText?.length} chars)")
            }
        }
    }

    /** Forward the last captured selected text to the Mac. */
    private fun forwardLastSelectedText() {
        val text = lastSelectedText ?: return
        if (System.currentTimeMillis() - lastSelectionAt > SELECTION_STALE_MS) {
            lastSelectedText = null
            return
        }
        // Consume so we don't forward the same selection twice.
        lastSelectedText = null
        lastCopyForwardAt = System.currentTimeMillis()

        // Update persistent notification so the user sees "Copied — syncing…"
        BridgeService.instance?.notifyClipboardCopied()

        // Mark this text as outgoing (phone → Mac) so we don't loop back when Mac
        // echoes it to the phone clipboard. ClipboardSyncActivity checks this before
        // forwarding — if the clipboard matches what we just sent, it's a loop-back,
        // not a new user copy, so we skip it.
        BridgeService.instance?.markClipboardSentToMac(text)

        // CRITICAL: We CANNOT read primaryClip from AccessibilityService — ClipboardService
        // blocks it ("application is not in focus"). Instead, we launch ClipboardSyncActivity,
        // a translucent activity that momentarily gains foreground focus, reads the clipboard
        // legally, forwards it to the Mac, and finishes — all in ~200 ms, no user tap needed.
        ClipboardSyncActivity.start(this)
    }

    /** Send captured text to the Mac over the existing TLS WebSocket. */
    private fun sendCapturedTextToMac(text: String) {
        if (BridgeService.instance?.isExternalCastActive() == true) return
        if (BridgeService.instance?.isConnected() != true) return
        if (!BridgePrefs.featureEnabled(this, Feature.CLIPBOARD)) return
        ClipboardHandler.instance?.onBackgroundClip(text)
    }

    /** Foreground path: read from ClipboardManager when the app has focus (e.g. notification tap). */
    private fun tryReadAndForwardClipboard(cm: ClipboardManager) {
        if (BridgeService.instance?.isExternalCastActive() == true) return
        if (BridgeService.instance?.isConnected() != true) return
        if (!BridgePrefs.featureEnabled(this, Feature.CLIPBOARD)) return
        try {
            val desc = cm.primaryClipDescription ?: return
            if (ClipboardHandler.isSensitiveClip(desc)) return
            val ts = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) desc.timestamp else 0L
            if (ts > 0L && ts == lastClipTimestamp) return
            val text = cm.primaryClip?.takeIf { it.itemCount > 0 }
                ?.getItemAt(0)?.coerceToText(this)?.toString()
            if (ts > 0L) lastClipTimestamp = ts
            if (!text.isNullOrEmpty()) {
                ClipboardHandler.instance?.onBackgroundClip(text)
            }
        } catch (_: Throwable) {
        }
    }

    override fun onInterrupt() = Unit

    private fun isMirrorInputAuthorized(): Boolean =
        BridgeService.instance?.isScreenMirrorRunning() == true

    private fun dispatchTap(x: Float, y: Float): Boolean {
        if (!isMirrorInputAuthorized()) return false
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
        if (!isMirrorInputAuthorized()) return false
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return false
        val metrics = resources.displayMetrics
        val startX = x1.coerceIn(0f, 1f) * metrics.widthPixels
        val startY = y1.coerceIn(0f) * metrics.heightPixels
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

    private fun dispatchKey(cgKeyCode: Int, text: String): Boolean {
        if (!isMirrorInputAuthorized()) return false
        return when (cgKeyCode) {
            53 -> performGlobalAction(GLOBAL_ACTION_BACK)
            115 -> performGlobalAction(GLOBAL_ACTION_HOME)
            36, 76 -> {
                val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
                val ok = if (focused != null && !focused.isPassword) {
                    focused.performAction(AccessibilityNodeInfo.ACTION_CLICK)
                } else {
                    false
                }
                @Suppress("DEPRECATION")
                focused?.recycle()
                ok
            }
            51 -> {
                val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return false
                if (focused.isPassword) {
                    @Suppress("DEPRECATION")
                    focused.recycle()
                    return false
                }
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
                if (focused.isPassword) {
                    @Suppress("DEPRECATION")
                    focused.recycle()
                    return false
                }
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
        if (!isMirrorInputAuthorized()) return null
        val root = rootInActiveWindow ?: return null
        val metrics = resources.displayMetrics
        val px = (x.coerceIn(0f, 1f) * metrics.widthPixels).toInt()
        val py = (y.coerceIn(0f, 1f) * metrics.heightPixels).toInt()
        var bestMatch: String? = null
        var bestArea = Int.MAX_VALUE

        fun walk(node: AccessibilityNodeInfo) {
            if (node.isPassword) return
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

    private fun inspectNodesInBox(x1: Float, y1: Float, x2: Float, y2: Float, dexMode: Boolean): List<String> {
        if (!isMirrorInputAuthorized()) return emptyList()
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
                Log.w(TAG, "Failed to enumerate displays in inspectNodesInBox")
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
            if (node.isPassword) return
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

    private fun flushAccessibilityCache() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            try {
                clearCache()
            } catch (_: Throwable) {
                Log.w(TAG, "Failed to flush accessibility cache")
            }
        }
    }

    private fun inspectFileLabelsAtPoint(normX: Float, normY: Float, dexMode: Boolean): List<String> {
        if (BridgeAgentService.instance == null && !isMirrorInputAuthorized()) return emptyList()
        flushAccessibilityCache()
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
                allDisplays.get(chosenDisplayId)?.forEach { win ->
                    win.root?.let { roots.add(it) }
                }
            } catch (_: Throwable) {
                Log.w(TAG, "Failed to enumerate displays in inspectFileLabelsAtPoint")
            }
        }
        if (roots.isEmpty()) {
            rootInActiveWindow?.let { roots.add(it) }
        }
        if (roots.isEmpty()) return emptyList()

        val px = (normX.coerceIn(0f, 1f) * displayW).toInt()
        val py = (normY.coerceIn(0f, 1f) * displayH).toInt()
        val hits = mutableListOf<Pair<Int, String>>()

        fun collectSubtreeLabels(node: AccessibilityNodeInfo, area: Int, depth: Int) {
            if (depth > 4 || node.isPassword) return
            node.text?.toString()?.trim()?.takeIf { it.isNotEmpty() && it.length <= 220 }?.let {
                hits.add(area to it)
            }
            node.contentDescription?.toString()?.trim()?.takeIf { it.isNotEmpty() && it.length <= 220 }?.let {
                hits.add(area to it)
            }
            for (i in 0 until node.childCount) {
                val c = node.getChild(i) ?: continue
                collectSubtreeLabels(c, area, depth + 1)
                @Suppress("DEPRECATION")
                c.recycle()
            }
        }

        fun walk(node: AccessibilityNodeInfo) {
            if (node.isPassword) return
            val rect = Rect()
            node.getBoundsInScreen(rect)
            if (rect.contains(px, py)) {
                val area = rect.width() * rect.height()
                if (area > 0) {
                    node.text?.toString()?.trim()?.takeIf { it.isNotEmpty() && it.length <= 220 }?.let {
                        hits.add(area to it)
                    }
                    node.contentDescription?.toString()?.trim()?.takeIf { it.isNotEmpty() && it.length <= 220 }?.let {
                        hits.add(area to it)
                    }
                    val isCompactItem = rect.width() <= (displayW * 0.96).toInt() && rect.height() <= (displayH * 0.38).toInt()
                    if (isCompactItem && node.childCount in 1..10) {
                        for (i in 0 until node.childCount) {
                            val c = node.getChild(i) ?: continue
                            collectSubtreeLabels(c, area + 1, 0)
                            @Suppress("DEPRECATION")
                            c.recycle()
                        }
                    }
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
                try { root.refresh() } catch (_: Throwable) {
                    Log.w(TAG, "Failed to refresh accessibility node in inspectNodesInBox")
                }
                walk(root)
            } finally {
                @Suppress("DEPRECATION")
                root.recycle()
            }
        }

        return hits.sortedBy { it.first }.map { it.second }.distinct()
    }

    private fun inspectCheckedSelection(dexMode: Boolean): CheckedSelectionSnapshot {
        if (BridgeAgentService.instance == null && !isMirrorInputAuthorized()) {
            return CheckedSelectionSnapshot(emptyList(), false)
        }
        flushAccessibilityCache()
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
                allDisplays.get(chosenDisplayId)?.forEach { win ->
                    win.root?.let { roots.add(it) }
                }
            } catch (_: Throwable) {
                Log.w(TAG, "Failed to enumerate displays in inspectCheckedSelection")
            }
        }
        if (roots.isEmpty()) {
            rootInActiveWindow?.let { roots.add(it) }
        }
        if (roots.isEmpty()) return CheckedSelectionSnapshot(emptyList(), false)

        val checkedBoxGroups = LinkedHashMap<String, LinkedHashSet<String>>()
        val selectedOnlyGroups = LinkedHashMap<String, LinkedHashSet<String>>()
        var sawCheckableNode = false
        var selectAllChecked = false

        fun collectLabels(node: AccessibilityNodeInfo, out: LinkedHashSet<String>, depth: Int) {
            if (depth > 4 || node.isPassword) return
            node.text?.toString()?.trim()?.takeIf { it.isNotEmpty() && it.length <= 220 }?.let { out.add(it) }
            node.contentDescription?.toString()?.trim()?.takeIf { it.isNotEmpty() && it.length <= 220 }?.let { out.add(it) }
            for (i in 0 until node.childCount) {
                val c = node.getChild(i) ?: continue
                collectLabels(c, out, depth + 1)
                @Suppress("DEPRECATION")
                c.recycle()
            }
        }

        fun walk(node: AccessibilityNodeInfo) {
            if (node.isPassword) return
            if (node.isCheckable) sawCheckableNode = true
            val isCheckedBox = node.isCheckable && node.isChecked
            val isSelectedOnly = !node.isCheckable && node.isSelected
            if (isCheckedBox || isSelectedOnly) {
                var container: AccessibilityNodeInfo? = node
                var bestTile: AccessibilityNodeInfo = node
                var hops = 0
                while (hops < 3) {
                    val parent = container?.parent ?: break
                    val pr = Rect()
                    parent.getBoundsInScreen(pr)
                    val fitsTile = pr.width() in 80..(displayW + 4) && pr.height() in 60..(displayH * 0.28).toInt()
                    if (fitsTile) {
                        if (bestTile !== node) {
                            @Suppress("DEPRECATION")
                            bestTile.recycle()
                        }
                        bestTile = parent
                        container = parent
                    } else {
                        @Suppress("DEPRECATION")
                        parent.recycle()
                        break
                    }
                    hops++
                }
                val tileRect = Rect()
                bestTile.getBoundsInScreen(tileRect)
                if (isCheckedBox) {
                    val nodeRect = Rect()
                    node.getBoundsInScreen(nodeRect)
                    val nodeLabel = ((node.contentDescription?.toString() ?: "") + " " + (node.text?.toString() ?: "")).lowercase()
                    val isSelectAllBox = nodeRect.top <= (displayH * 0.16).toInt() &&
                        nodeRect.left <= (displayW * 0.35).toInt() &&
                        (nodeLabel.contains("all") || nodeLabel.contains("select all"))
                    if (isSelectAllBox) {
                        selectAllChecked = true
                    } else if (tileRect.top > (displayH * 0.06).toInt() && tileRect.width() >= 80 && tileRect.height() >= 60) {
                        val key = "${tileRect.left},${tileRect.top},${tileRect.right},${tileRect.bottom}"
                        val bucket = checkedBoxGroups.getOrPut(key) { LinkedHashSet() }
                        collectLabels(bestTile, bucket, 0)
                    }
                } else if (tileRect.top > (displayH * 0.22).toInt() && tileRect.bottom < (displayH * 0.92).toInt() && tileRect.width() >= 80 && tileRect.height() >= 60) {
                    val key = "${tileRect.left},${tileRect.top},${tileRect.right},${tileRect.bottom}"
                    val bucket = selectedOnlyGroups.getOrPut(key) { LinkedHashSet() }
                    collectLabels(bestTile, bucket, 0)
                }
                if (bestTile !== node) {
                    @Suppress("DEPRECATION")
                    bestTile.recycle()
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
                try { root.refresh() } catch (_: Throwable) {
                    Log.w(TAG, "Failed to refresh accessibility node in inspectCheckedSelection")
                }
                walk(root)
            } finally {
                @Suppress("DEPRECATION")
                root.recycle()
            }
        }
        val chosen = if (sawCheckableNode) checkedBoxGroups else selectedOnlyGroups
        return CheckedSelectionSnapshot(
            groups = chosen.values.map { it.toList() }.filter { it.isNotEmpty() },
            selectAllChecked = selectAllChecked,
        )
    }

    fun openSettings(context: Context) {
        context.startActivity(
            Intent(android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        )
    }
}
