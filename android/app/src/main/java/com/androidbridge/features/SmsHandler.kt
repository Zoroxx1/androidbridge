package com.androidbridge.features

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.ContactsContract
import android.provider.Telephony
import android.telephony.SmsManager
import android.util.Log
import com.androidbridge.shared.Feature
import com.androidbridge.shared.Packet
import com.google.gson.JsonObject
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import java.util.concurrent.ConcurrentHashMap

/**
 * SMS feature — Android side, with Contact name resolution synced via PhoneLookup.
 */
class SmsHandler(
    context: Context,
    private val sink: Packet.Sink,
    private val enabled: () -> Boolean,
) {
    companion object {
        private const val TAG = "AndroidBridge/sms"
    }

    private val appContext = context.applicationContext
    private val ioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val loadingHistory = java.util.concurrent.atomic.AtomicBoolean(false)
    private val contactNameCache = ConcurrentHashMap<String, String>()
    private var receiver: BroadcastReceiver? = null

    private val smsReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context, intent: Intent) {
            if (!enabled()) return
            if (intent.action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION) return

            val messages = Telephony.Sms.Intents.getMessagesFromIntent(intent) ?: return
            val first = messages.firstOrNull() ?: return
            val body = messages.joinToString("") { it.displayMessageBody ?: "" }
            val from = first.displayOriginatingAddress ?: "unknown"
            val timestamp = if (first.timestampMillis > 0) {
                first.timestampMillis
            } else {
                System.currentTimeMillis()
            }

            sink.sendPacket(
                Packet.build(
                    Packet.TYPE to Packet.SMS,
                    "from" to from,
                    "contact_name" to lookupContactName(from),
                    "body" to body,
                    "timestamp" to timestamp,
                ),
            )
            Log.i(TAG, "forwarded sms from $from")
        }
    }

    /** Loads recent inbox and sent SMS messages with resolved contact names. */
    fun loadHistory() {
        if (!enabled()) return
        if (!loadingHistory.compareAndSet(false, true)) return
        ioScope.launch {
            try {
                contactNameCache.clear()
                queryBox(Telephony.Sms.Inbox.CONTENT_URI, "in")
                queryBox(Telephony.Sms.Sent.CONTENT_URI, "out")
                sink.sendPacket(Packet.build(Packet.TYPE to Packet.SMS_HISTORY_DONE))
                Log.i(TAG, "sms history synced")
            } catch (t: Throwable) {
                Log.w(TAG, "loadHistory failed: ${t.message}")
            } finally {
                loadingHistory.set(false)
            }
        }
    }

    private fun queryBox(uri: Uri, direction: String) {
        val projection = arrayOf(
            Telephony.Sms.ADDRESS,
            Telephony.Sms.BODY,
            Telephony.Sms.DATE,
        )
        appContext.contentResolver.query(
            uri,
            projection,
            null,
            null,
            "${Telephony.Sms.DATE} DESC",
        )?.use { cursor ->
            val addrIdx = cursor.getColumnIndex(Telephony.Sms.ADDRESS)
            val bodyIdx = cursor.getColumnIndex(Telephony.Sms.BODY)
            val dateIdx = cursor.getColumnIndex(Telephony.Sms.DATE)
            var count = 0
            while (cursor.moveToNext() && count < 500) {
                val address = if (addrIdx >= 0) cursor.getString(addrIdx) ?: "" else ""
                val body = if (bodyIdx >= 0) cursor.getString(bodyIdx) ?: "" else ""
                val date = if (dateIdx >= 0) cursor.getLong(dateIdx) else 0L
                if (address.isEmpty() || body.isEmpty()) continue
                sink.sendPacket(
                    Packet.build(
                        Packet.TYPE to Packet.SMS_HISTORY,
                        "from" to address,
                        "contact_name" to lookupContactName(address),
                        "body" to body,
                        "timestamp" to date,
                        "direction" to direction,
                    ),
                )
                count++
            }
        }
    }

    private fun lookupContactName(number: String): String {
        if (number.isBlank()) return ""
        contactNameCache[number]?.let { return it }
        if (appContext.checkSelfPermission(Manifest.permission.READ_CONTACTS) != PackageManager.PERMISSION_GRANTED) {
            return ""
        }
        val normalized = number.filter { it.isDigit() || it == '+' }
        if (normalized.isEmpty()) return ""
        val resolved = try {
            val lookupUri = Uri.withAppendedPath(
                ContactsContract.PhoneLookup.CONTENT_FILTER_URI,
                Uri.encode(normalized),
            )
            appContext.contentResolver.query(
                lookupUri,
                arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { c ->
                if (c.moveToFirst()) c.getString(0) ?: "" else ""
            } ?: ""
        } catch (_: Throwable) {
            ""
        }
        contactNameCache[number] = resolved
        return resolved
    }

    fun register() {
        if (receiver != null) return
        loadHistory()
        val filter = IntentFilter(Telephony.Sms.Intents.SMS_RECEIVED_ACTION)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            appContext.registerReceiver(smsReceiver, filter, Context.RECEIVER_EXPORTED)
        } else {
            appContext.registerReceiver(smsReceiver, filter)
        }
        receiver = smsReceiver
        Log.i(TAG, "registered")
    }

    fun unregister() {
        val current = receiver ?: return
        receiver = null
        try {
            appContext.unregisterReceiver(current)
        } catch (t: Throwable) {
            Log.w(TAG, "unregister: ${t.message}")
        }
    }

    fun sendSms(to: String, body: String) {
        if (to.isEmpty() || body.isEmpty()) return
        if (!enabled()) return
        try {
            val smsManager = appContext.getSystemService(SmsManager::class.java)
            if (smsManager == null) {
                Log.w(TAG, "SmsManager unavailable")
                return
            }
            val parts = smsManager.divideMessage(body)
            if (parts.size == 1) {
                smsManager.sendTextMessage(to, null, body, null, null)
            } else {
                smsManager.sendMultipartTextMessage(to, null, parts, null, null)
            }
            Log.i(TAG, "sent ${parts.size} part(s) to $to")
        } catch (t: Throwable) {
            Log.w(TAG, "send failed: ${t.message}")
        }
    }

    fun handlePacket(json: JsonObject) {
        when (Packet.type(json)) {
            Packet.SEND_SMS -> sendSms(
                to = Packet.string(json, "to"),
                body = Packet.string(json, "body"),
            )
            Packet.SYNC_SMS -> loadHistory()
        }
    }

    fun isFeature(): Feature = Feature.SMS
}
