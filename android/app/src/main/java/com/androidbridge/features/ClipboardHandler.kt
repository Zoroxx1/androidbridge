package com.androidbridge.features

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.Log
import com.androidbridge.shared.ClipboardCacheProvider
import com.androidbridge.shared.Feature
import com.androidbridge.shared.Packet
import com.google.gson.JsonObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream

/**
 * Clipboard sync — Android side, bidirectional & privacy-hardened (SEC-04).
 *
 * - Inspects `primaryClipDescription` BEFORE reading `primaryClip` to skip sensitive
 *   password-manager clips (`EXTRA_IS_SENSITIVE`) and duplicate timestamps.
 * - Inbound Mac images are written to private app cache via `ClipboardCacheProvider`
 *   (zero MediaStore / Gallery pollution).
 */
class ClipboardHandler(
    context: Context,
    private val sink: Packet.Sink,
    private val enabled: () -> Boolean,
) {
    companion object {
        private const val TAG = "AndroidBridge/clipboard"
        private const val ECHO_WINDOW_MS = 1_000L
        private const val EXTRA_IS_SENSITIVE_COMPAT = "android.content.extra.IS_SENSITIVE"

        @Volatile
        var instance: ClipboardHandler? = null

        fun isSensitiveClip(desc: ClipDescription?): Boolean {
            if (desc == null) return false
            val extras = desc.extras ?: return false
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                if (extras.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE, false)) return true
            }
            return extras.getBoolean(EXTRA_IS_SENSITIVE_COMPAT, false)
        }
    }

    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private var listener: ClipboardManager.OnPrimaryClipChangedListener? = null
    private var lastSentText: String = ""

    @Volatile
    private var lastSeenClipTimestamp: Long = 0L

    @Volatile
    private var lastTouchedAt = 0L

    init {
        instance = this
    }

    private val clipboard
        get() = appContext.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager

    private val changeListener = ClipboardManager.OnPrimaryClipChangedListener {
        onLocalClipChanged()
    }

    fun register() {
        if (listener != null) return
        listener = changeListener
        clipboard.addPrimaryClipChangedListener(changeListener)
        Log.i(TAG, "watching clipboard")
    }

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

    /** Sends clipboard text captured safely after EXTRA_IS_SENSITIVE & timestamp checks. */
    fun onBackgroundClip(text: String) {
        if (com.androidbridge.service.BridgeService.instance?.isExternalCastActive() == true) return
        if (!enabled()) return
        if (isEcho()) return
        if (text == lastSentText) return
        lastSentText = text
        lastTouchedAt = System.currentTimeMillis()
        sink.sendPacket(Packet.build(Packet.TYPE to Packet.CLIPBOARD, "content" to text))
    }

    fun syncFromForeground() {
        onLocalClipChanged()
    }

    private fun onLocalClipChanged() {
        if (com.androidbridge.service.BridgeService.instance?.isExternalCastActive() == true) return
        if (!enabled()) return
        if (isEcho()) return

        val desc = clipboard.primaryClipDescription ?: return
        if (isSensitiveClip(desc)) return
        val ts = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) desc.timestamp else 0L
        if (ts > 0L && ts == lastSeenClipTimestamp) return

        val clip = clipboard.primaryClip ?: return
        if (clip.itemCount == 0) return
        if (ts > 0L) lastSeenClipTimestamp = ts

        val item = clip.getItemAt(0)
        lastTouchedAt = System.currentTimeMillis()

        val imageUri = item.uri
        if (desc.hasMimeType("image/*") && imageUri != null) {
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
        if (text.isEmpty() || text == lastSentText) return
        lastSentText = text
        sink.sendPacket(
            Packet.build(
                Packet.TYPE to Packet.CLIPBOARD,
                "content" to text,
            ),
        )
    }

    fun handlePacket(json: JsonObject) {
        if (Packet.type(json) != Packet.CLIPBOARD) return
        if (com.androidbridge.service.BridgeService.instance?.isExternalCastActive() == true) return
        if (!enabled()) return

        val content = Packet.string(json, "content")
        if (content.isEmpty()) return

        lastTouchedAt = System.currentTimeMillis()

        val clip = if (content.startsWith("base64:")) {
            val bytes = try {
                Base64.decode(content.removePrefix("base64:"), Base64.DEFAULT)
            } catch (_: Throwable) {
                Log.w(TAG, "bad base64 clipboard payload")
                return
            }
            buildImageClip(bytes)
                ?: run {
                    Log.w(TAG, "clipboard image could not be stored")
                    return
                }
        } else {
            lastSentText = content
            ClipData.newPlainText("AndroidBridge", content)
        }

        mainHandler.post {
            clipboard.setPrimaryClip(clip)
            lastTouchedAt = System.currentTimeMillis()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                clipboard.primaryClipDescription?.timestamp?.let { if (it > 0L) lastSeenClipTimestamp = it }
            }
        }
    }

    private fun buildImageClip(png: ByteArray): ClipData? {
        val uri = publishImageToPrivateCache(png) ?: return null
        return ClipData.newUri(appContext.contentResolver, "Image", uri)
    }

    private fun publishImageToPrivateCache(png: ByteArray): Uri? = try {
        val dir = ClipboardCacheProvider.cacheDir(appContext)
        val name = "clip_${System.currentTimeMillis()}.png"
        val file = File(dir, name)
        FileOutputStream(file).use { it.write(png) }
        ClipboardCacheProvider.pruneCache(appContext)
        ClipboardCacheProvider.uriFor(name)
    } catch (t: Throwable) {
        Log.w(TAG, "cache publish failed: ${t.message}")
        null
    }

    private fun isEcho(): Boolean =
        System.currentTimeMillis() - lastTouchedAt < ECHO_WINDOW_MS

    private fun readImagePng(uri: Uri): String? = try {
        val stream = appContext.contentResolver.openInputStream(uri) ?: return null
        stream.use { input ->
            val bitmap = BitmapFactory.decodeStream(input) ?: return null
            val out = ByteArrayOutputStream()
            bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, out)
            bitmap.recycle()
            Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
        }
    } catch (_: Throwable) {
        null
    }

    fun isFeature(): Feature = Feature.CLIPBOARD
}
