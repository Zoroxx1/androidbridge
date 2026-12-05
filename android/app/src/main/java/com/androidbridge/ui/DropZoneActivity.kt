package com.androidbridge.ui

import android.app.Activity
import android.content.ClipData
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.util.Log
import android.view.DragEvent
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.TextView
import com.androidbridge.service.BridgeAgentService
import kotlinx.coroutines.launch
import java.util.UUID

/**
 * Part 1 — Translucent edge-strip Activity launched on the Mirror or DeX display
 * to capture real Android system drags (`ACTION_DRAG_STARTED`, `ACTION_DROP`, `ACTION_DRAG_ENDED`)
 * carrying `ClipData` `content://` URIs from My Files, Files by Google, Gallery, etc.
 *
 * Being a real Activity on the same display allows calling `requestDragAndDropPermissions(event)`,
 * which grants read access to cross-app content URIs without converting URIs to file paths.
 */
class DropZoneActivity : Activity() {

    companion object {
        private const val TAG = "AndroidBridge/dropzone"
    }

    private var activeDragId: String = ""
    private lateinit var stripView: FrameLayout
    private lateinit var hintLabel: TextView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        BridgeAgentService.start(this)

        // Position as a 48px-wide translucent edge strip on the right edge of the display
        // without blocking touch events outside the strip.
        window.apply {
            addFlags(
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            )
            setGravity(Gravity.END or Gravity.CENTER_VERTICAL)
            val params = attributes
            params.width = 48
            params.height = WindowManager.LayoutParams.MATCH_PARENT
            attributes = params
        }

        val bg = GradientDrawable().apply {
            setColor(Color.argb(36, 0, 137, 123))
            cornerRadius = 12f
        }
        stripView = FrameLayout(this).apply {
            background = bg
            alpha = 0.08f
        }
        hintLabel = TextView(this).apply {
            text = "⇢"
            textSize = 18f
            setTextColor(Color.WHITE)
            gravity = Gravity.CENTER
            visibility = View.INVISIBLE
        }
        stripView.addView(
            hintLabel,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        setContentView(stripView)

        stripView.setOnDragListener { _, event -> handleDragEvent(event) }
    }

    private fun handleDragEvent(event: DragEvent): Boolean {
        when (event.action) {
            DragEvent.ACTION_DRAG_STARTED -> {
                val dragId = UUID.randomUUID().toString()
                activeDragId = dragId
                val desc = event.clipDescription
                val mimes = mutableListOf<String>()
                if (desc != null) {
                    for (i in 0 until desc.mimeTypeCount) {
                        mimes.add(desc.getMimeType(i))
                    }
                }
                stripView.alpha = 0.72f
                hintLabel.visibility = View.VISIBLE
                val dm = resources.displayMetrics
                val dispId = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) display?.displayId ?: 0 else 0
                // The overlay host in this same process usually owns the drag already; forwarding a
                // second `drag_started` would fork one drag into two sessions on the Mac.
                val overlayOwnsDrag = BridgeAgentService.instance?.hasActiveDragOverlayHosts() == true
                if (!overlayOwnsDrag) {
                    // ClipDescription mimeTypeCount is not an item count — report 0 (unknown) so the
                    // Mac never shows a fabricated "1 item"/"N items" estimate.
                    BridgeAgentService.instance?.notifyDragStarted(
                        dragId = dragId,
                        mimeTypes = mimes,
                        estimatedCount = 0,
                        displayId = dispId,
                        displayWidth = dm.widthPixels,
                        displayHeight = dm.heightPixels,
                    )
                }
                Log.i(TAG, "ACTION_DRAG_STARTED dragId=$dragId mimes=$mimes")
                return true
            }

            DragEvent.ACTION_DRAG_ENTERED -> {
                stripView.alpha = 0.95f
                return true
            }

            DragEvent.ACTION_DRAG_EXITED -> {
                stripView.alpha = 0.65f
                return true
            }

            DragEvent.ACTION_DROP -> {
                val dragId = activeDragId.ifEmpty { UUID.randomUUID().toString() }
                val perms = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    requestDragAndDropPermissions(event)
                } else {
                    null
                }
                val clip: ClipData? = event.clipData
                val uris = mutableListOf<Pair<Int, Uri>>()
                if (clip != null) {
                    for (i in 0 until clip.itemCount) {
                        val uri = clip.getItemAt(i)?.uri ?: continue
                        uris.add(i to uri)
                    }
                }
                if (uris.isNotEmpty()) {
                    val agent = BridgeAgentService.instance
                    if (agent != null) {
                        // SMOOTH-01: Retain DragAndDropPermissions and resolve metadata off the UI thread.
                        agent.serviceScope.launch {
                            val resolvedItems = uris.map { (idx, uri) -> resolveUriMeta(index = idx, uri = uri) }
                            agent.registerDragPayload(dragId, perms, resolvedItems)
                            Log.i(TAG, "ACTION_DROP dragId=$dragId items=${resolvedItems.size}")
                        }
                    } else {
                        try { perms?.release() } catch (_: Throwable) {}
                    }
                    return true
                } else {
                    try {
                        perms?.release()
                    } catch (_: Throwable) {
                    }
                    Log.w(TAG, "ACTION_DROP had no URI items")
                    return false
                }
            }

            DragEvent.ACTION_DRAG_ENDED -> {
                stripView.alpha = 0.08f
                hintLabel.visibility = View.INVISIBLE
                val dragId = activeDragId
                activeDragId = ""
                if (dragId.isNotEmpty()) {
                    BridgeAgentService.instance?.notifyDragEnded(dragId, event.result)
                }
                return true
            }

            else -> return true
        }
    }

    private fun resolveUriMeta(index: Int, uri: Uri): BridgeAgentService.DragItemEntry {
        var name = uri.lastPathSegment?.substringAfterLast('/')?.ifBlank { null } ?: "file_$index"
        var size = 0L
        var mime = contentResolver.getType(uri) ?: "application/octet-stream"
        var isDir = mime == DocumentsContract.Document.MIME_TYPE_DIR || isTreeUriSafe(uri)

        try {
            val projection = arrayOf(
                OpenableColumns.DISPLAY_NAME,
                OpenableColumns.SIZE,
                DocumentsContract.Document.COLUMN_MIME_TYPE,
            )
            contentResolver.query(uri, projection, null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (nameIdx >= 0) {
                        cursor.getString(nameIdx)?.takeIf { it.isNotBlank() }?.let { name = it }
                    }
                    val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) {
                        size = cursor.getLong(sizeIdx)
                    }
                    val mimeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)
                    if (mimeIdx >= 0 && !cursor.isNull(mimeIdx)) {
                        cursor.getString(mimeIdx)?.takeIf { it.isNotBlank() }?.let {
                            mime = it
                            if (it == DocumentsContract.Document.MIME_TYPE_DIR) isDir = true
                        }
                    }
                }
            }
        } catch (_: Throwable) {
        }

        return BridgeAgentService.DragItemEntry(
            index = index,
            uri = uri,
            name = name,
            mime = mime,
            size = size,
            isDir = isDir,
        )
    }

    private fun isTreeUriSafe(uri: Uri): Boolean =
        try {
            DocumentsContract.isTreeUri(uri)
        } catch (_: Throwable) {
            false
        }
}
