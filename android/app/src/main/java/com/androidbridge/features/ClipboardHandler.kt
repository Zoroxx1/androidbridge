package com.androidbridge.features

import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Base64
import android.util.Log
import com.androidbridge.shared.Feature
import com.androidbridge.shared.Packet
import com.google.gson.JsonObject
import java.io.ByteArrayOutputStream

/**
 * Clipboard sync — Android side, bidirectional.
 *
 * Outbound: every primary-clip change becomes {"type":"clipboard","content":"..."}.
 * Images are published to MediaStore.Images and sent as
 * {"type":"clipboard","content":"base64:<png>","mime":"image/png"}.
 *
 * Inbound: a clipboard frame from the Mac is written to the system clipboard. Images
 * land as a real `content://` URI in ClipData (through MediaStore), so the user can
 * paste them into any app — not as an opaque base64 string.
 *
 * ECHO PREVENTION: after either direction fires we ignore our own listener for one
 * second. Without that debounce two devices hand the same string back and forth
 * forever — the loop the spec calls out explicitly.
 */
class ClipboardHandler(
    context: Context,
    private val sink: Packet.Sink,
    private val enabled: () -> Boolean,
) {
    companion object {
        private const val TAG = "AndroidBridge/clipboard"
        private const val ECHO_WINDOW_MS = 1_000L
        private const val IMAGE_DIR = "AndroidBridge"

        @Volatile
        var instance: ClipboardHandler? = null
    }

    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private var listener: ClipboardManager.OnPrimaryClipChangedListener? = null
    private var lastSentText: String = ""

    init {
        instance = this
    }

    /** Timestamp of the last frame we produced or consumed, used to drop the echo. */
    @Volatile
    private var lastTouchedAt = 0L

    private val clipboard
        get() = appContext.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager

    private val changeListener = ClipboardManager.OnPrimaryClipChangedListener {
        onLocalClipChanged()
    }

    /** Starts watching. Idempotent. */
    fun register() {
        if (listener != null) return
        listener = changeListener
        clipboard.addPrimaryClipChangedListener(changeListener)
        Log.i(TAG, "watching clipboard")
    }

    /** Stops watching. Idempotent. */
    fun unregister() {
        if (instance === this) instance = null
        val current = listener ?: return
        listener = null
        try {
            clipboard.removePrimaryClipChangedListener(current)
        } catch (t: Throwable) {
            Log.w(TAG, "unregister: ${t.message}")
        }
    }

    /** Sends clipboard text captured from accessibility service in the background. */
    fun onBackgroundClip(text: String) {
        if (!enabled()) return
        if (isEcho()) return
        if (text == lastSentText) return
        lastSentText = text
        lastTouchedAt = System.currentTimeMillis()
        sink.sendPacket(Packet.build(Packet.TYPE to Packet.CLIPBOARD, "content" to text))
    }

    /** Reads the primary clip right now (e.g. when MainActivity gains window focus). */
    fun syncFromForeground() {
        onLocalClipChanged()
    }

    private fun onLocalClipChanged() {
        if (!enabled()) return
        if (isEcho()) return

        val clip = clipboard.primaryClip ?: return
        if (clip.itemCount == 0) return
        val item = clip.getItemAt(0)

        lastTouchedAt = System.currentTimeMillis()

        // An image clip is the common case worth getting right: publish the pixels
        // and ship them as base64 PNG so the Mac can paste them anywhere.
        val imageUri = item.uri
        if (clip.description.hasMimeType("image/*") && imageUri != null) {
            val png = readImagePng(imageUri)
            if (png != null) {
                sink.sendPacket(
                    Packet.build(
                        Packet.TYPE to Packet.CLIPBOARD,
                        "content" to "base64:$png",
                        "mime" to "image/png",
                    ),
                )
                return
            }
        }

        val text = item.coerceToText(appContext)?.toString() ?: return
        if (text.isEmpty()) return
        sink.sendPacket(
            Packet.build(
                Packet.TYPE to Packet.CLIPBOARD,
                "content" to text,
            ),
        )
    }

    /** Applies a clipboard frame that arrived from the Mac. */
    fun handlePacket(json: JsonObject) {
        if (Packet.type(json) != Packet.CLIPBOARD) return
        if (!enabled()) return

        val content = Packet.string(json, "content")
        if (content.isEmpty()) return

        // Mark the write as ours so the listener above does not bounce it back.
        lastTouchedAt = System.currentTimeMillis()

        val clip = if (content.startsWith("base64:")) {
            val bytes = try {
                Base64.decode(content.removePrefix("base64:"), Base64.DEFAULT)
            } catch (t: Throwable) {
                Log.w(TAG, "bad base64 clipboard payload")
                return
            }
            buildImageClip(bytes)
                ?: run {
                    Log.w(TAG, "clipboard image could not be stored")
                    return
                }
        } else {
            ClipData.newPlainText("AndroidBridge", content)
        }

        mainHandler.post {
            clipboard.setPrimaryClip(clip)
            lastTouchedAt = System.currentTimeMillis()
        }
    }

    /**
     * Publishes PNG bytes into MediaStore.Images and wraps the resulting content://
     * URI in ClipData, so the image is a first-class clipboard item that any app can
     * read back. Returns null when the image cannot be published.
     */
    private fun buildImageClip(png: ByteArray): ClipData? {
        val uri = publishImage(png) ?: return null
        return ClipData.newUri(appContext.contentResolver, "AndroidBridge", uri)
    }

    private fun publishImage(png: ByteArray): Uri? {
        val name = "bridge-${System.currentTimeMillis()}.png"
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, name)
                put(MediaStore.Images.Media.MIME_TYPE, "image/png")
                put(
                    MediaStore.Images.Media.RELATIVE_PATH,
                    "${android.os.Environment.DIRECTORY_PICTURES}/$IMAGE_DIR",
                )
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
            val uri = appContext.contentResolver.insert(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                values,
            ) ?: return null
            try {
                appContext.contentResolver.openOutputStream(uri)?.use { it.write(png) }
                values.clear()
                values.put(MediaStore.Images.Media.IS_PENDING, 0)
                appContext.contentResolver.update(uri, values, null, null)
                uri
            } catch (t: Throwable) {
                Log.w(TAG, "publish failed: ${t.message}")
                appContext.contentResolver.delete(uri, null, null)
                null
            }
        } else {
            // API 26–28: the clipboard toggle does not request storage permission,
            // so there is no writable shared location to publish into. Falling back
            // to a plain-text clip keeps the feature working instead of failing.
            null
        }
    }

    /** True while the one-second echo window is still open. */
    private fun isEcho(): Boolean =
        System.currentTimeMillis() - lastTouchedAt < ECHO_WINDOW_MS

    /** Decodes a content URI into PNG bytes when it points at an image. */
    private fun readImagePng(uri: Uri): String? = try {
        val stream = appContext.contentResolver.openInputStream(uri) ?: return null
        stream.use { input ->
            val bitmap = BitmapFactory.decodeStream(input) ?: return null
            val out = ByteArrayOutputStream()
            bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, out)
            bitmap.recycle()
            Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
        }
    } catch (t: Throwable) {
        null
    }

    fun isFeature(): Feature = Feature.CLIPBOARD
}
