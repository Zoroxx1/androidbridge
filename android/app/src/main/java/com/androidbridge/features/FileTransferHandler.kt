package com.androidbridge.features

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.util.Log
import com.androidbridge.R
import com.androidbridge.shared.Feature
import com.androidbridge.shared.Packet
import com.google.gson.JsonObject
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream

/**
 * File transfer — Android side.
 *
 * Supports multi-file selection and notification-only progress (channel `file_transfer`,
 * IMPORTANCE_LOW, 0-100% progress bar, auto-dismissing completion notification).
 */
class FileTransferHandler(
    context: Context,
    private val sink: Packet.Sink,
    private val enabled: () -> Boolean,
    private val onProgress: (name: String, done: Long, total: Long) -> Unit,
) {
    companion object {
        private const val TAG = "AndroidBridge/files"
        private const val CHUNK_SIZE = 64 * 1024
        private const val DOWNLOAD_DIR = "AndroidBridge"
        private const val MAX_NAME_LENGTH = 120
        private const val FILE_CHANNEL_ID = "file_transfer"
        private const val PROGRESS_INTERVAL_MS = 250L

        /** Multi-file document picker intent. */
        fun createMultiFilePickerIntent(): Intent =
            Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
                putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            }
    }

    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private var channelCreated = false
    private var lastNotificationAt = 0L

    // ------------------------------------------------------------- outbound

    /** Resolves metadata for a content:// URI and streams it to the Mac. */
    fun sendFile(uri: Uri) {
        val size = appContext.contentResolver.query(uri, null, null, null, null)?.use { c ->
            val i = c.getColumnIndex(OpenableColumns.SIZE)
            if (i >= 0 && c.moveToFirst() && !c.isNull(i)) c.getLong(i) else 0L
        } ?: 0L
        val name = appContext.contentResolver.query(uri, null, null, null, null)?.use { c ->
            val i = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            if (i >= 0 && c.moveToFirst()) c.getString(i) else null
        } ?: "file"
        sendFile(uri, name, size)
    }

    /** Streams a content:// or file:// URI to the Mac. Runs on the caller's thread. */
    fun sendFile(uri: Uri, displayName: String, size: Long, destination: String = "") {
        if (!enabled()) return
        val name = sanitize(displayName)
        val input: InputStream = try {
            appContext.contentResolver.openInputStream(uri)
        } catch (t: Throwable) {
            Log.w(TAG, "cannot open $uri: ${t.message}")
            return
        } ?: run {
            Log.w(TAG, "cannot open $uri")
            return
        }

        streamOutbound(input, name, size, destination)
    }

    /** Streams a local filesystem File to the Mac (used by screen-mirror file drag). */
    fun sendLocalFile(file: File, destination: String = "") {
        if (!enabled() || !file.exists() || !file.isFile) return
        val name = sanitize(file.name)
        val input = try {
            FileInputStream(file)
        } catch (t: Throwable) {
            Log.w(TAG, "cannot open ${file.path}: ${t.message}")
            return
        }
        streamOutbound(input, name, file.length(), destination)
    }

    private fun streamOutbound(
        input: InputStream,
        name: String,
        size: Long,
        destination: String,
    ) {
        input.use { stream ->
            val startFields = mutableListOf<Pair<String, Any?>>(
                Packet.TYPE to Packet.FILE_START,
                "name" to name,
                "size" to size,
            )
            if (destination.isNotEmpty()) {
                startFields.add("destination" to destination)
            }
            sink.sendPacket(Packet.build(*startFields.toTypedArray()))
            showTransferNotification("Sending: $name", name, 0, ongoing = true)

            val buffer = ByteArray(CHUNK_SIZE)
            var sent = 0L
            while (true) {
                val read = stream.read(buffer)
                if (read <= 0) break
                sink.sendBinary(buffer.copyOf(read))
                sent += read
                if (size > 0) {
                    onProgress(name, sent, size)
                    val now = System.currentTimeMillis()
                    if (now - lastNotificationAt >= PROGRESS_INTERVAL_MS) {
                        lastNotificationAt = now
                        val percent = ((sent * 100) / size).toInt().coerceIn(0, 100)
                        showTransferNotification("Sending: $name", name, percent, ongoing = true)
                    }
                }
            }
            sink.sendPacket(
                Packet.build(
                    Packet.TYPE to Packet.FILE_END,
                    "name" to name,
                    "size" to sent,
                ),
            )
            showCompleteNotification("✓ Sent: $name", name)
            Log.i(TAG, "sent $name ($sent bytes)")
        }
    }

    // -------------------------------------------------------------- inbound

    private var incomingName: String? = null
    private var incomingSize: Long = 0
    private var incomingWritten: Long = 0
    private var incomingTarget: OutputStream? = null
    private var incomingFile: File? = null
    private var incomingTempFile: File? = null
    private var incomingUri: Uri? = null

    /** First step of an inbound transfer. */
    private fun beginIncoming(json: JsonObject) {
        val name = sanitize(Packet.string(json, "name"))
        val size = Packet.long(json, "size")
        abortIncoming()
        incomingName = name
        incomingSize = size
        incomingWritten = 0
        try {
            when (val target = createTarget(name)) {
                is FileTarget -> {
                    incomingFile = target.file
                    incomingTempFile = target.tempFile
                    incomingTarget = FileOutputStream(target.tempFile)
                }
                is StreamTarget -> {
                    incomingUri = target.uri
                    incomingTarget = target.stream
                }
            }
            onProgress(name, 0, size)
            showTransferNotification("Receiving: $name", name, 0, ongoing = true)
        } catch (t: Throwable) {
            Log.w(TAG, "cannot start incoming file: ${t.message}")
            incomingName = null
            incomingTarget = null
        }
    }

    /** One 64 KB chunk. */
    private fun writeChunk(bytes: ByteArray) {
        val stream = incomingTarget ?: return
        try {
            stream.write(bytes)
            incomingWritten += bytes.size
            val name = incomingName ?: "file"
            onProgress(name, incomingWritten, incomingSize)
            val now = System.currentTimeMillis()
            if (incomingSize > 0 && now - lastNotificationAt >= PROGRESS_INTERVAL_MS) {
                lastNotificationAt = now
                val percent = ((incomingWritten * 100) / incomingSize).toInt().coerceIn(0, 100)
                showTransferNotification("Receiving: $name", name, percent, ongoing = true)
            }
        } catch (t: Throwable) {
            Log.w(TAG, "chunk write failed: ${t.message}")
            abortIncoming()
        }
    }

    /** Last step: flush, close, then publish the row. */
    private fun finishIncoming(@Suppress("UNUSED_PARAMETER") json: JsonObject) {
        val stream = incomingTarget ?: return
        val name = incomingName ?: "file"
        try {
            stream.flush()
            stream.close()
        } catch (t: Throwable) {
            Log.w(TAG, "finish failed: ${t.message}")
        } finally {
            incomingUri?.let { uri ->
                try {
                    val values = ContentValues().apply {
                        put(MediaStore.Downloads.IS_PENDING, 0)
                    }
                    appContext.contentResolver.update(uri, values, null, null)
                } catch (t: Throwable) {
                    Log.w(TAG, "publish failed: ${t.message}")
                }
            }
            val finalFile = incomingFile
            val tempFile = incomingTempFile
            if (finalFile != null && tempFile != null) {
                val target = nonCollidingFile(finalFile)
                if (!tempFile.renameTo(target)) {
                    tempFile.copyTo(target, overwrite = false)
                    tempFile.delete()
                }
                android.media.MediaScannerConnection.scanFile(
                    appContext,
                    arrayOf(target.absolutePath),
                    null,
                    null,
                )
            }
            Log.i(TAG, "received $name ($incomingWritten bytes)")
            showCompleteNotification("✓ Saved: $name", name)
        }

        incomingTarget = null
        incomingFile = null
        incomingTempFile = null
        incomingUri = null
        incomingName = null
        incomingSize = 0
        incomingWritten = 0
    }

    private fun abortIncoming() {
        try {
            incomingTarget?.close()
        } catch (t: Throwable) {
            Log.w(TAG, "abort: ${t.message}")
        }
        try {
            incomingTempFile?.delete()
        } catch (_: Throwable) {
        }
        incomingUri?.let { uri ->
            try {
                appContext.contentResolver.delete(uri, null, null)
            } catch (t: Throwable) {
                Log.w(TAG, "cleanup failed: ${t.message}")
            }
        }
        incomingTarget = null
        incomingFile = null
        incomingTempFile = null
        incomingUri = null
        incomingName = null
    }

    private fun ensureChannel(): NotificationManager? {
        val manager = appContext.getSystemService(NotificationManager::class.java) ?: return null
        if (!channelCreated && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                FILE_CHANNEL_ID,
                "File transfers",
                NotificationManager.IMPORTANCE_LOW,
            )
            manager.createNotificationChannel(channel)
            channelCreated = true
        }
        return manager
    }

    private fun showTransferNotification(title: String, key: String, progress: Int, ongoing: Boolean) {
        val manager = ensureChannel() ?: return
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(appContext, FILE_CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(appContext)
        }
        val notification = builder
            .setSmallIcon(R.drawable.ic_stat_bridge)
            .setContentTitle(title)
            .setProgress(100, progress, false)
            .setOngoing(ongoing)
            .setOnlyAlertOnce(true)
            .build()
        try {
            manager.notify(key.hashCode(), notification)
        } catch (_: SecurityException) {
        }
    }

    private fun showCompleteNotification(title: String, key: String) {
        val manager = ensureChannel() ?: return
        val id = key.hashCode()
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(appContext, FILE_CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(appContext)
        }
        val notification = builder
            .setSmallIcon(R.drawable.ic_stat_bridge)
            .setContentTitle(title)
            .setOngoing(false)
            .setAutoCancel(true)
            .build()
        try {
            manager.notify(id, notification)
            mainHandler.postDelayed({ manager.cancel(id) }, 3_000L)
        } catch (_: SecurityException) {
        }
    }

    // --------------------------------------------------------------- storage

    private sealed class Target
    private class FileTarget(val file: File, val tempFile: File) : Target()
    private class StreamTarget(val stream: OutputStream, val uri: Uri) : Target()

    private fun nonCollidingFile(desired: File): File {
        if (!desired.exists()) return desired
        val parent = desired.parentFile ?: return desired
        val base = desired.nameWithoutExtension
        val ext = desired.extension
        for (n in 2..999) {
            val candidate = if (ext.isNotEmpty()) File(parent, "$base ($n).$ext") else File(parent, "$base ($n)")
            if (!candidate.exists()) return candidate
        }
        return File(parent, "${System.currentTimeMillis()}_${desired.name}")
    }

    private fun createTarget(name: String): Target {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, name)
                put(MediaStore.Downloads.MIME_TYPE, mimeType(name))
                put(
                    MediaStore.Downloads.RELATIVE_PATH,
                    "${Environment.DIRECTORY_DOWNLOADS}/$DOWNLOAD_DIR",
                )
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val uri = appContext.contentResolver.insert(
                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                values,
            ) ?: throw IOException("insert returned null")
            val stream = appContext.contentResolver.openOutputStream(uri)
                ?: throw IOException("no output stream")
            StreamTarget(stream, uri)
        } else {
            @Suppress("DEPRECATION")
            val dir = File(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                DOWNLOAD_DIR,
            )
            if (!dir.exists() && !dir.mkdirs()) throw IOException("cannot create $dir")
            val temp = File(dir, ".ab_${System.currentTimeMillis()}_$name.part")
            FileTarget(File(dir, name), temp)
        }
    }

    private fun mimeType(name: String): String = when (name.substringAfterLast('.', "").lowercase()) {
        "jpg", "jpeg" -> "image/jpeg"
        "png" -> "image/png"
        "gif" -> "image/gif"
        "webp" -> "image/webp"
        "mp4" -> "video/mp4"
        "mkv" -> "video/x-matroska"
        "pdf" -> "application/pdf"
        "txt" -> "text/plain"
        "apk" -> "application/vnd.android.package-archive"
        else -> "application/octet-stream"
    }

    private fun sanitize(name: String): String {
        val leaf = File(name.replace('\u0000', '_')).name
        val cleaned = leaf
            .substringAfterLast('/')
            .substringAfterLast('\\')
            .replace(Regex("[\\r\\n\\t\\u0000]"), "")
            .trim()
            .take(MAX_NAME_LENGTH)
        return if (cleaned.isEmpty() || cleaned == "." || cleaned == "..") "file" else cleaned
    }

    // --------------------------------------------------------------- routing

    fun handlePacket(json: JsonObject) {
        when (Packet.type(json)) {
            Packet.FILE_START -> if (enabled()) beginIncoming(json)
            Packet.FILE_END -> finishIncoming(json)
            Packet.FILE_REQUEST -> {
                Log.i(TAG, "mac requested ${Packet.string(json, "uri")}")
            }
        }
    }

    fun handleBinary(bytes: ByteArray) {
        if (incomingTarget == null) return
        writeChunk(bytes)
    }

    fun isFeature(): Feature = Feature.FILES
}
