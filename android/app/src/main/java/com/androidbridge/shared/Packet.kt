package com.androidbridge.shared

import com.google.gson.JsonArray
import com.google.gson.JsonObject
import com.google.gson.JsonParser

/**
 * The wire protocol. One JSON object per text frame, keyed by "type".
 * Every shape here is mirrored exactly by the Mac's PacketProtocol.swift.
 */
object Packet {

    const val TYPE = "type"

    // Android -> Mac
    const val SMS = "sms"
    const val SMS_HISTORY = "sms_history"
    const val SMS_HISTORY_DONE = "sms_history_done"
    const val SMS_THREADS = "sms_threads"
    const val SMS_READ_STATE = "sms_read_state"
    const val SMS_TRUNCATED = "sms_truncated"
    const val INCOMING_CALL = "incoming_call"
    const val NOTIFICATION = "notification"
    const val NOTIF_REMOVED = "notif_removed"
    const val NOTIF_STATUS = "notif_status"
    const val CLIPBOARD = "clipboard"
    const val FILE_START = "file_start"
    const val FILE_END = "file_end"
    const val FILE_PROGRESS = "file_progress"
    const val HANDOFF = "handoff"
    const val HANDOFF_FROM_ANDROID = "handoff_from_android"
    const val HANDOFF_TO_ANDROID = "handoff_to_android"
    const val PAIR_OK = "pair_ok"
    const val PAIR_CONFIRMED = "pair_confirmed"
    const val STATUS = "status"
    const val VIDEO_FORMAT = "video_format"
    const val VIDEO_ROTATION = "video_rotation"
    const val AUDIO_CONFIG = "audio_config"
    const val AUDIO_START = "audio_start"
    const val AUDIO_STOP = "audio_stop"
    const val CALL_STATE = "call_state"
    const val CALL_ENDED = "call_ended"
    const val CONTACT = "contact"
    const val CONTACTS_DONE = "contacts_done"
    const val CALL_LOG = "call_log"
    const val CALL_LOG_DONE = "call_log_done"
    const val MIRROR_PERMISSION_NEEDED = "mirror_permission_needed"
    const val DEX_UNAVAILABLE = "dex_unavailable"
    const val WEBCAM_CAMERAS = "webcam_cameras"
    const val WEBCAM_FORMAT = "webcam_format"
    const val WEBCAM_AUDIO_CONFIG = "webcam_audio_config"
    const val WEBCAM_STOPPED = "webcam_stopped"
    const val WEBCAM_PAUSED = "webcam_paused"
    const val WEBCAM_RESUMED = "webcam_resumed"
    const val WEBCAM_ERROR = "webcam_error"
    const val WEBCAM_ROTATION = "webcam_rotation"
    const val DRAG_FILES_RESOLVED = "drag_files_resolved"
    const val BATTERY = "battery"

    // Mac -> Android
    const val SEND_SMS = "send_sms"
    const val SYNC_SMS = "sync_sms"
    const val SYNC_SMS_THREAD = "sync_sms_thread"
    const val SMS_MARK_READ = "sms_mark_read"
    const val CALL_ACTION = "call_action"
    const val DIAL_OUT = "dial_out"
    const val NOTIF_ACTION = "notif_action"
    const val SYNC_NOTIFICATIONS = "sync_notifications"
    const val OPEN_NOTIF_SETTINGS = "open_notif_settings"
    const val INPUT = "input"
    const val MIRROR_CONTROL = "mirror_control"
    const val MIRROR_START = "mirror_start"
    const val DEX_HINT = "dex_hint"
    const val DEX_TOGGLE = "dex_toggle"
    const val DRAG_FILE_REQUEST = "drag_file_request"
    const val DRAG_FILE_BOX = "drag_file_box"
    const val WEBCAM_START = "webcam_start"
    const val WEBCAM_STOP = "webcam_stop"
    const val WEBCAM_SELECT = "webcam_select"
    const val WEBCAM_QUALITY = "webcam_quality"
    const val WEBCAM_MIC = "webcam_mic"
    const val WEBCAM_TORCH = "webcam_torch"
    const val WEBCAM_ZOOM = "webcam_zoom"
    const val FILE_CHUNK = "file_chunk"
    const val FILE_REQUEST = "file_request"
    const val PAIR = "pair"
    const val AUTH = "auth"
    const val UNPAIR = "unpair"
    const val MAC_STATUS = "mac_status"
    const val SET_FEATURE = "set_feature"
    const val CAST_STATE = "cast_state"
    const val PICK_FILE_TO_MAC = "pick_file_to_mac"
    const val LINK_PING = "link_ping"
    const val LINK_PONG = "link_pong"
    const val SYNC_CONTACTS = "sync_contacts"
    const val RTC_OFFER = "rtc_offer"
    const val RTC_ANSWER = "rtc_answer"
    const val RTC_CANDIDATE = "rtc_candidate"

    /** Convenience builder for clipboard text frames. */
    fun clipboard(text: String): String =
        build(TYPE to CLIPBOARD, "content" to text)

    /** Thrown out to the socket. Implemented by ConnectionManager. */
    interface Sink {
        /** Sends one JSON text frame. Safe from any thread. */
        fun sendPacket(json: String)

        /** Sends one binary frame (file chunk or H.264 access unit). Safe from any thread. */
        fun sendBinary(data: ByteArray)

        /** Sends one ephemeral binary frame without offline queuing or activity accounting. */
        fun sendEphemeral(data: ByteArray) {}
    }

    /** Parses a frame, returning null instead of throwing on malformed input. */
    fun parse(raw: String): JsonObject? = try {
        val element = JsonParser.parseString(raw)
        if (element.isJsonObject) element.asJsonObject else null
    } catch (t: Throwable) {
        null
    }

    fun type(json: JsonObject): String = string(json, TYPE)

    fun string(json: JsonObject, key: String): String =
        json.get(key)?.takeIf { !it.isJsonNull }?.asString ?: ""

    fun long(json: JsonObject, key: String): Long =
        json.get(key)?.takeIf { !it.isJsonNull }?.asLong ?: 0L

    fun int(json: JsonObject, key: String): Int =
        json.get(key)?.takeIf { !it.isJsonNull }?.asInt ?: 0

    fun double(json: JsonObject, key: String): Double =
        json.get(key)?.takeIf { !it.isJsonNull }?.asDouble ?: 0.0

    /** Reads a JSON array of strings, e.g. the notification action titles. */
    fun stringList(json: JsonObject, key: String): List<String> =
        json.get(key)?.takeIf { !it.isJsonNull && it.isJsonArray }
            ?.asJsonArray
            ?.mapNotNull { element ->
                if (element.isJsonPrimitive) element.asString else null
            }
            ?: emptyList()

    /**
     * Builds a frame from key/value pairs.
     */
    fun build(vararg pairs: Pair<String, Any?>): String {
        val out = JsonObject()
        for ((key, value) in pairs) {
            when (value) {
                null -> out.add(key, com.google.gson.JsonNull.INSTANCE)
                is String -> out.addProperty(key, value)
                is Number -> out.addProperty(key, value)
                is Boolean -> out.addProperty(key, value)
                is List<*> -> {
                    val array = JsonArray()
                    for (element in value) {
                        when (element) {
                            null -> Unit
                            is Number -> array.add(element)
                            is Boolean -> array.add(element)
                            else -> array.add(element.toString())
                        }
                    }
                    out.add(key, array)
                }
                else -> out.addProperty(key, value.toString())
            }
        }
        return out.toString()
    }
}
