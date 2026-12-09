package com.androidbridge.features

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.ContactsContract
import android.provider.Telephony
import android.telephony.SmsManager
import android.util.Log
import com.androidbridge.shared.Feature
import com.androidbridge.shared.Packet
import com.google.gson.JsonArray
import com.google.gson.JsonObject
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.util.concurrent.ConcurrentHashMap

/**
 * SMS feature — Android side (F6):
 *  - `sms_threads` conversation summary first
 *  - On-demand per-thread message paging (`sync_sms_thread` -> `LIMIT 50 OFFSET n` + `sms_truncated`)
 *  - Live `ContentObserver` on `content://sms` emitting `sms_read_state` without polling
 *  - Delegated `sms_mark_read` (`ACTION_VIEW` on thread URI + re-query)
 */
class SmsHandler(
    context: Context,
    private val sink: Packet.Sink,
    private val enabled: () -> Boolean,
) {
    companion object {
        private const val TAG = "AndroidBridge/sms"
        private const val PAGE_LIMIT = 50
    }

    private data class ThreadSummary(
        val threadId: Long,
        var address: String,
        var snippet: String,
        var timestamp: Long,
        var messageCount: Int,
        var unreadCount: Int,
    ) {
        val read: Boolean get() = unreadCount == 0
    }

    private val appContext = context.applicationContext
    private val ioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val loadingHistory = java.util.concurrent.atomic.AtomicBoolean(false)
    private val contactNameCache = ConcurrentHashMap<String, String>()
    private val lastUnreadByThread = ConcurrentHashMap<Long, Int>()
    private var receiver: BroadcastReceiver? = null
    private var smsObserver: ContentObserver? = null
    private var observerDebounceJob: Job? = null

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
            val threadId = try {
                Telephony.Threads.getOrCreateThreadId(appContext, from)
            } catch (_: Throwable) {
                0L
            }

            sink.sendPacket(
                Packet.build(
                    Packet.TYPE to Packet.SMS,
                    "from" to from,
                    "thread_id" to threadId,
                    "read" to false,
                    "direction" to "in",
                    "contact_name" to lookupContactName(from),
                    "body" to body,
                    "timestamp" to timestamp,
                ),
            )
            Log.i(TAG, "forwarded sms from $from (thread_id=$threadId)")
        }
    }

    /** Loads conversation thread summaries (`sms_threads`) and newest messages per thread. */
    fun loadHistory() {
        if (!enabled()) return
        if (!loadingHistory.compareAndSet(false, true)) return
        ioScope.launch {
            try {
                contactNameCache.clear()
                val threads = loadThreadSummaries()
                emitThreads(threads)
                for (t in threads.take(25)) {
                    loadThreadPageSync(threadId = t.threadId, offset = 0, limit = PAGE_LIMIT)
                }
                sink.sendPacket(Packet.build(Packet.TYPE to Packet.SMS_HISTORY_DONE))
                Log.i(TAG, "sms threads + initial pages synced (${threads.size} threads)")
            } catch (t: Throwable) {
                Log.w(TAG, "loadHistory failed: ${t.message}")
            } finally {
                loadingHistory.set(false)
            }
        }
    }

    private fun loadThreadPageAsync(threadId: Long, offset: Int, limit: Int) {
        if (!enabled() || threadId <= 0L) return
        ioScope.launch {
            try {
                loadThreadPageSync(threadId, offset.coerceAtLeast(0), limit.coerceIn(1, 100))
                sink.sendPacket(
                    Packet.build(
                        Packet.TYPE to Packet.SMS_HISTORY_DONE,
                        "thread_id" to threadId,
                    ),
                )
            } catch (t: Throwable) {
                Log.w(TAG, "loadThreadPage failed thread_id=$threadId: ${t.message}")
            }
        }
    }

    private fun loadThreadSummaries(): List<ThreadSummary> {
        val byThread = linkedMapOf<Long, ThreadSummary>()
        val canonicalMap = loadCanonicalAddresses()

        // 1. Primary query over content://mms-sms/conversations?simple=true
        try {
            val simpleUri = Uri.parse("content://mms-sms/conversations?simple=true")
            appContext.contentResolver.query(
                simpleUri,
                arrayOf("_id", "date", "message_count", "recipient_ids", "snippet", "read"),
                null,
                null,
                "date DESC",
            )?.use { cursor ->
                val idIdx = cursor.getColumnIndex("_id")
                val dateIdx = cursor.getColumnIndex("date")
                val cntIdx = cursor.getColumnIndex("message_count")
                val recipIdx = cursor.getColumnIndex("recipient_ids")
                val snipIdx = cursor.getColumnIndex("snippet")
                val readIdx = cursor.getColumnIndex("read")
                while (cursor.moveToNext() && byThread.size < 120) {
                    val tid = if (idIdx >= 0) cursor.getLong(idIdx) else 0L
                    if (tid <= 0L) continue
                    val rawDate = if (dateIdx >= 0) cursor.getLong(dateIdx) else 0L
                    val ts = if (rawDate in 1L..99_999_999_999L) rawDate * 1000L else rawDate
                    val count = if (cntIdx >= 0) cursor.getInt(cntIdx) else 0
                    val snippet = if (snipIdx >= 0) cursor.getString(snipIdx) ?: "" else ""
                    val isRead = if (readIdx >= 0) cursor.getInt(readIdx) != 0 else true
                    val recips = if (recipIdx >= 0) cursor.getString(recipIdx) ?: "" else ""
                    val address = recips.split(' ').firstOrNull()?.toLongOrNull()?.let { canonicalMap[it] }.orEmpty()
                    byThread[tid] = ThreadSummary(
                        threadId = tid,
                        address = address,
                        snippet = snippet,
                        timestamp = ts,
                        messageCount = count.coerceAtLeast(1),
                        unreadCount = if (isRead) 0 else 1,
                    )
                }
            }
        } catch (t: Throwable) {
            Log.d(TAG, "simple conversations query fallback: ${t.message}")
        }

        // 2. Refine addresses, unread counts, and fallback threads from Telephony.Sms.CONTENT_URI
        val projection = arrayOf(
            Telephony.Sms._ID,
            Telephony.Sms.THREAD_ID,
            Telephony.Sms.ADDRESS,
            Telephony.Sms.BODY,
            Telephony.Sms.DATE,
            Telephony.Sms.READ,
            Telephony.Sms.TYPE,
        )
        val unreadCounts = HashMap<Long, Int>()
        try {
            appContext.contentResolver.query(
                Telephony.Sms.CONTENT_URI,
                projection,
                null,
                null,
                "${Telephony.Sms.DATE} DESC",
            )?.use { cursor ->
                val tidIdx = cursor.getColumnIndex(Telephony.Sms.THREAD_ID)
                val addrIdx = cursor.getColumnIndex(Telephony.Sms.ADDRESS)
                val bodyIdx = cursor.getColumnIndex(Telephony.Sms.BODY)
                val dateIdx = cursor.getColumnIndex(Telephony.Sms.DATE)
                val readIdx = cursor.getColumnIndex(Telephony.Sms.READ)
                val typeIdx = cursor.getColumnIndex(Telephony.Sms.TYPE)
                var scanned = 0
                while (cursor.moveToNext() && scanned < 2500) {
                    scanned++
                    val tid = if (tidIdx >= 0) cursor.getLong(tidIdx) else 0L
                    if (tid <= 0L) continue
                    val addr = if (addrIdx >= 0) cursor.getString(addrIdx) ?: "" else ""
                    val body = if (bodyIdx >= 0) cursor.getString(bodyIdx) ?: "" else ""
                    val date = if (dateIdx >= 0) cursor.getLong(dateIdx) else 0L
                    val readVal = if (readIdx >= 0) cursor.getInt(readIdx) else 1
                    val msgType = if (typeIdx >= 0) cursor.getInt(typeIdx) else Telephony.Sms.MESSAGE_TYPE_INBOX
                    if (readVal == 0 && msgType == Telephony.Sms.MESSAGE_TYPE_INBOX) {
                        unreadCounts[tid] = (unreadCounts[tid] ?: 0) + 1
                    }
                    val existing = byThread[tid]
                    if (existing == null) {
                        byThread[tid] = ThreadSummary(
                            threadId = tid,
                            address = addr,
                            snippet = body,
                            timestamp = date,
                            messageCount = 1,
                            unreadCount = if (readVal == 0 && msgType == Telephony.Sms.MESSAGE_TYPE_INBOX) 1 else 0,
                        )
                    } else {
                        if (existing.address.isBlank() && addr.isNotBlank()) {
                            existing.address = addr
                        }
                        if (existing.snippet.isBlank() && body.isNotBlank()) {
                            existing.snippet = body
                        }
                        if (date > existing.timestamp) {
                            existing.timestamp = date
                        }
                    }
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "sms summary scan failed: ${t.message}")
        }

        for ((tid, summary) in byThread) {
            val u = unreadCounts[tid] ?: summary.unreadCount
            summary.unreadCount = u
            lastUnreadByThread[tid] = u
        }

        return byThread.values
            .filter { it.address.isNotBlank() || it.snippet.isNotBlank() }
            .sortedByDescending { it.timestamp }
    }

    private fun loadCanonicalAddresses(): Map<Long, String> {
        val out = HashMap<Long, String>()
        try {
            appContext.contentResolver.query(
                Uri.parse("content://mms-sms/canonical-addresses"),
                arrayOf("_id", "address"),
                null,
                null,
                null,
            )?.use { c ->
                val idIdx = c.getColumnIndex("_id")
                val addrIdx = c.getColumnIndex("address")
                while (c.moveToNext()) {
                    val id = if (idIdx >= 0) c.getLong(idIdx) else -1L
                    val addr = if (addrIdx >= 0) c.getString(addrIdx) ?: "" else ""
                    if (id >= 0L && addr.isNotBlank()) out[id] = addr
                }
            }
        } catch (_: Throwable) {
        }
        return out
    }

    private fun emitThreads(threads: List<ThreadSummary>) {
        val arr = JsonArray()
        for (t in threads) {
            val obj = JsonObject().apply {
                addProperty("thread_id", t.threadId)
                addProperty("address", t.address)
                addProperty("contact_name", lookupContactName(t.address))
                addProperty("snippet", t.snippet)
                addProperty("timestamp", t.timestamp)
                addProperty("message_count", t.messageCount)
                addProperty("read", t.read)
                addProperty("unread_count", t.unreadCount)
            }
            arr.add(obj)
        }
        val frame = JsonObject().apply {
            addProperty(Packet.TYPE, Packet.SMS_THREADS)
            add("threads", arr)
        }
        sink.sendPacket(frame.toString())
    }

    private fun loadThreadPageSync(threadId: Long, offset: Int, limit: Int) {
        val projection = arrayOf(
            Telephony.Sms._ID,
            Telephony.Sms.THREAD_ID,
            Telephony.Sms.ADDRESS,
            Telephony.Sms.BODY,
            Telephony.Sms.DATE,
            Telephony.Sms.READ,
            Telephony.Sms.TYPE,
        )
        appContext.contentResolver.query(
            Telephony.Sms.CONTENT_URI,
            projection,
            "${Telephony.Sms.THREAD_ID} = ?",
            arrayOf(threadId.toString()),
            "${Telephony.Sms.DATE} DESC",
        )?.use { cursor ->
            val total = cursor.count
            val idIdx = cursor.getColumnIndex(Telephony.Sms._ID)
            val tidIdx = cursor.getColumnIndex(Telephony.Sms.THREAD_ID)
            val addrIdx = cursor.getColumnIndex(Telephony.Sms.ADDRESS)
            val bodyIdx = cursor.getColumnIndex(Telephony.Sms.BODY)
            val dateIdx = cursor.getColumnIndex(Telephony.Sms.DATE)
            val readIdx = cursor.getColumnIndex(Telephony.Sms.READ)
            val typeIdx = cursor.getColumnIndex(Telephony.Sms.TYPE)

            var fetched = 0
            if (cursor.moveToPosition(offset)) {
                do {
                    val msgId = if (idIdx >= 0) cursor.getLong(idIdx) else 0L
                    val tid = if (tidIdx >= 0) cursor.getLong(tidIdx) else threadId
                    val address = if (addrIdx >= 0) cursor.getString(addrIdx) ?: "" else ""
                    val body = if (bodyIdx >= 0) cursor.getString(bodyIdx) ?: "" else ""
                    val date = if (dateIdx >= 0) cursor.getLong(dateIdx) else 0L
                    val isRead = if (readIdx >= 0) cursor.getInt(readIdx) != 0 else true
                    val msgType = if (typeIdx >= 0) cursor.getInt(typeIdx) else Telephony.Sms.MESSAGE_TYPE_INBOX
                    val direction = if (msgType == Telephony.Sms.MESSAGE_TYPE_INBOX) "in" else "out"

                    sink.sendPacket(
                        Packet.build(
                            Packet.TYPE to Packet.SMS_HISTORY,
                            "message_id" to msgId,
                            "thread_id" to tid,
                            "from" to address,
                            "contact_name" to lookupContactName(address),
                            "body" to body,
                            "timestamp" to date,
                            "read" to isRead,
                            "direction" to direction,
                        ),
                    )
                    fetched++
                } while (fetched < limit && cursor.moveToNext())
            }

            val shown = (offset + fetched).coerceAtMost(total)
            if (shown < total) {
                sink.sendPacket(
                    Packet.build(
                        Packet.TYPE to Packet.SMS_TRUNCATED,
                        "thread_id" to threadId,
                        "shown" to shown,
                        "total" to total,
                    ),
                )
            }
        }
    }

    private fun syncReadStateDiffs() {
        if (!enabled()) return
        val currentUnread = HashMap<Long, Int>()
        try {
            appContext.contentResolver.query(
                Telephony.Sms.Inbox.CONTENT_URI,
                arrayOf(Telephony.Sms.THREAD_ID, Telephony.Sms.READ),
                "${Telephony.Sms.READ} = 0",
                null,
                null,
            )?.use { cursor ->
                val tidIdx = cursor.getColumnIndex(Telephony.Sms.THREAD_ID)
                while (cursor.moveToNext()) {
                    val tid = if (tidIdx >= 0) cursor.getLong(tidIdx) else 0L
                    if (tid > 0L) currentUnread[tid] = (currentUnread[tid] ?: 0) + 1
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "syncReadStateDiffs failed: ${t.message}")
            return
        }

        val allThreadIds = (lastUnreadByThread.keys + currentUnread.keys).toSet()
        for (tid in allThreadIds) {
            val prev = lastUnreadByThread[tid] ?: 0
            val now = currentUnread[tid] ?: 0
            if (prev != now) {
                lastUnreadByThread[tid] = now
                sink.sendPacket(
                    Packet.build(
                        Packet.TYPE to Packet.SMS_READ_STATE,
                        "thread_id" to tid,
                        "read" to (now == 0),
                        "unread_count" to now,
                    ),
                )
            }
        }
    }

    private fun delegateMarkRead(threadIds: List<Long>) {
        if (threadIds.isEmpty()) {
            Log.i(TAG, "sms_mark_read outcome=blocked reason=empty")
            return
        }
        ioScope.launch {
            for ((index, tid) in threadIds.withIndex()) {
                if (tid <= 0L) continue
                try {
                    val intent = Intent(
                        Intent.ACTION_VIEW,
                        Uri.parse("content://mms-sms/conversations/$tid"),
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    appContext.startActivity(intent)
                    Log.i(TAG, "sms_mark_read outcome=delegated thread_id=$tid")
                } catch (t: Throwable) {
                    Log.w(TAG, "sms_mark_read outcome=blocked thread_id=$tid err=${t.message}")
                }
                if (index < threadIds.size - 1) {
                    delay(450L)
                }
            }
            delay(800L)
            syncReadStateDiffs()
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
        if (receiver == null) {
            loadHistory()
            val filter = IntentFilter(Telephony.Sms.Intents.SMS_RECEIVED_ACTION)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                appContext.registerReceiver(smsReceiver, filter, Context.RECEIVER_EXPORTED)
            } else {
                appContext.registerReceiver(smsReceiver, filter)
            }
            receiver = smsReceiver
        }
        if (smsObserver == null &&
            appContext.checkSelfPermission(Manifest.permission.READ_SMS) == PackageManager.PERMISSION_GRANTED
        ) {
            val obs = object : ContentObserver(mainHandler) {
                override fun onChange(selfChange: Boolean, uri: Uri?) {
                    observerDebounceJob?.cancel()
                    observerDebounceJob = ioScope.launch {
                        delay(350L)
                        syncReadStateDiffs()
                    }
                }
            }
            try {
                appContext.contentResolver.registerContentObserver(
                    Telephony.Sms.CONTENT_URI,
                    true,
                    obs,
                )
                smsObserver = obs
            } catch (t: Throwable) {
                Log.w(TAG, "registerContentObserver failed: ${t.message}")
            }
        }
        Log.i(TAG, "registered")
    }

    fun unregister() {
        observerDebounceJob?.cancel()
        observerDebounceJob = null
        smsObserver?.let {
            try {
                appContext.contentResolver.unregisterContentObserver(it)
            } catch (_: Throwable) {
            }
        }
        smsObserver = null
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
            Packet.SYNC_SMS_THREAD -> loadThreadPageAsync(
                threadId = Packet.long(json, "thread_id"),
                offset = Packet.int(json, "offset"),
                limit = Packet.int(json, "limit").takeIf { it > 0 } ?: PAGE_LIMIT,
            )
            Packet.SMS_MARK_READ -> {
                val ids = mutableListOf<Long>()
                val single = Packet.long(json, "thread_id")
                if (single > 0L) ids.add(single)
                json.getAsJsonArray("thread_ids")?.forEach { el ->
                    try {
                        val tid = el.asLong
                        if (tid > 0L && !ids.contains(tid)) ids.add(tid)
                    } catch (_: Throwable) {
                    }
                }
                delegateMarkRead(ids)
            }
        }
    }

    fun isFeature(): Feature = Feature.SMS
}
