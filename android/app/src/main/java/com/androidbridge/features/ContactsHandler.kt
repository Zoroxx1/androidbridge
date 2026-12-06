package com.androidbridge.features

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.provider.CallLog
import android.provider.ContactsContract
import android.util.Base64
import android.util.Log
import com.androidbridge.shared.Packet
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import java.io.ByteArrayOutputStream
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Syncs phone contacts (max 500, 48x48 base64 PNG thumbnails) and recent call logs
 * (max 100, newest first) to the Mac on Dispatchers.IO.
 */
class ContactsHandler(
    context: Context,
    private val sink: Packet.Sink,
) {
    companion object {
        private const val TAG = "AndroidBridge/contacts"
        private const val MAX_CONTACTS = 500
        private const val MAX_CALL_LOGS = 100
        private const val PHOTO_SIZE = 48
    }

    private val appContext = context.applicationContext
    private val ioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val syncing = AtomicBoolean(false)

    fun syncAll() {
        if (!syncing.compareAndSet(false, true)) return
        ioScope.launch {
            try {
                syncContacts()
                syncCallLogs()
            } catch (t: Throwable) {
                Log.w(TAG, "syncAll failed: ${t.message}")
            } finally {
                syncing.set(false)
            }
        }
    }

    private fun syncContacts() {
        if (!hasPermission(Manifest.permission.READ_CONTACTS)) {
            Log.d(TAG, "READ_CONTACTS not granted — skipping contacts sync")
            return
        }

        val projection = arrayOf(
            ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
            ContactsContract.CommonDataKinds.Phone.NUMBER,
            ContactsContract.CommonDataKinds.Phone.PHOTO_THUMBNAIL_URI,
            ContactsContract.CommonDataKinds.Phone.PHOTO_URI,
            ContactsContract.CommonDataKinds.Phone.CONTACT_ID,
        )

        val seenNumbers = HashSet<String>()
        var count = 0

        try {
            appContext.contentResolver.query(
                ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
                projection,
                null,
                null,
                "${ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} ASC",
            )?.use { cursor ->
                val nameIdx = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME)
                val numIdx = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.NUMBER)
                val thumbIdx = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.PHOTO_THUMBNAIL_URI)
                val photoIdx = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.PHOTO_URI)
                val idIdx = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.CONTACT_ID)

                while (cursor.moveToNext() && count < MAX_CONTACTS) {
                    val name = if (nameIdx >= 0) cursor.getString(nameIdx)?.trim() ?: "" else ""
                    val rawNumber = if (numIdx >= 0) cursor.getString(numIdx) ?: "" else ""
                    val number = normalizeNumber(rawNumber)
                    if (number.isEmpty() || !seenNumbers.add(number)) continue

                    val thumbUriStr = if (thumbIdx >= 0) cursor.getString(thumbIdx) else null
                    val photoUriStr = if (photoIdx >= 0) cursor.getString(photoIdx) else null
                    val contactId = if (idIdx >= 0 && !cursor.isNull(idIdx)) cursor.getLong(idIdx) else -1L
                    val photoBase64 = encodePhoto48(thumbUriStr, photoUriStr, contactId)

                    sink.sendPacket(
                        Packet.build(
                            Packet.TYPE to Packet.CONTACT,
                            "name" to name.ifEmpty { number },
                            "number" to number,
                            "photo" to photoBase64,
                        ),
                    )
                    count++
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "syncContacts failed: ${t.message}")
        } finally {
            sink.sendPacket(Packet.build(Packet.TYPE to Packet.CONTACTS_DONE))
            Log.i(TAG, "synced $count contacts")
        }
    }

    private fun syncCallLogs() {
        if (!hasPermission(Manifest.permission.READ_CALL_LOG)) {
            Log.d(TAG, "READ_CALL_LOG not granted — skipping call log sync")
            return
        }

        val projection = arrayOf(
            CallLog.Calls.NUMBER,
            CallLog.Calls.CACHED_NAME,
            CallLog.Calls.DATE,
            CallLog.Calls.DURATION,
            CallLog.Calls.TYPE,
        )

        var count = 0
        try {
            appContext.contentResolver.query(
                CallLog.Calls.CONTENT_URI,
                projection,
                null,
                null,
                "${CallLog.Calls.DATE} DESC",
            )?.use { cursor ->
                val numIdx = cursor.getColumnIndex(CallLog.Calls.NUMBER)
                val nameIdx = cursor.getColumnIndex(CallLog.Calls.CACHED_NAME)
                val dateIdx = cursor.getColumnIndex(CallLog.Calls.DATE)
                val durIdx = cursor.getColumnIndex(CallLog.Calls.DURATION)
                val typeIdx = cursor.getColumnIndex(CallLog.Calls.TYPE)

                while (cursor.moveToNext() && count < MAX_CALL_LOGS) {
                    val number = if (numIdx >= 0) normalizeNumber(cursor.getString(numIdx) ?: "") else ""
                    if (number.isEmpty()) continue
                    val name = if (nameIdx >= 0) cursor.getString(nameIdx) ?: "" else ""
                    val timestamp = if (dateIdx >= 0) cursor.getLong(dateIdx) else 0L
                    val duration = if (durIdx >= 0) cursor.getInt(durIdx) else 0
                    val rawType = if (typeIdx >= 0) cursor.getInt(typeIdx) else CallLog.Calls.INCOMING_TYPE
                    val callType = when (rawType) {
                        CallLog.Calls.OUTGOING_TYPE -> "outgoing"
                        CallLog.Calls.MISSED_TYPE -> "missed"
                        else -> "incoming"
                    }

                    sink.sendPacket(
                        Packet.build(
                            Packet.TYPE to Packet.CALL_LOG,
                            "number" to number,
                            "name" to name,
                            "timestamp" to timestamp,
                            "duration" to duration,
                            "callType" to callType,
                        ),
                    )
                    count++
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "syncCallLogs failed: ${t.message}")
        } finally {
            sink.sendPacket(Packet.build(Packet.TYPE to Packet.CALL_LOG_DONE))
            Log.i(TAG, "synced $count call logs")
        }
    }

    private fun encodePhoto48(
        thumbUriStr: String?,
        photoUriStr: String?,
        contactId: Long,
    ): String {
        for (uriStr in listOfNotNull(thumbUriStr, photoUriStr)) {
            if (uriStr.isBlank()) continue
            val encoded = encodePhotoStream { appContext.contentResolver.openInputStream(Uri.parse(uriStr)) }
            if (encoded.isNotEmpty()) return encoded
        }
        if (contactId > 0L) {
            val contactUri = ContactsContract.Contacts.CONTENT_URI.buildUpon()
                .appendPath(contactId.toString())
                .build()
            val encoded = encodePhotoStream {
                ContactsContract.Contacts.openContactPhotoInputStream(appContext.contentResolver, contactUri, false)
            }
            if (encoded.isNotEmpty()) return encoded
        }
        return ""
    }

    private fun encodePhotoStream(openStream: () -> java.io.InputStream?): String {
        return try {
            openStream()?.use { stream ->
                val bitmap = BitmapFactory.decodeStream(stream) ?: return ""
                val scaled = Bitmap.createScaledBitmap(bitmap, PHOTO_SIZE, PHOTO_SIZE, true)
                val out = ByteArrayOutputStream()
                scaled.compress(Bitmap.CompressFormat.PNG, 85, out)
                if (scaled !== bitmap) bitmap.recycle()
                scaled.recycle()
                Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
            } ?: ""
        } catch (_: Throwable) {
            ""
        }
    }

    private fun normalizeNumber(number: String): String =
        number.filter { it.isDigit() || it == '+' }

    private fun hasPermission(permission: String): Boolean =
        appContext.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED
}
