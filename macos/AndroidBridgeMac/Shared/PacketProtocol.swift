import Foundation

/// The wire protocol, mirrored byte-for-byte from AndroidBridge's Packet.kt.
///
/// Two decoding paths on purpose:
///  - `Packet` turns outbound payloads into JSON.
///  - `PacketRouter` parses inbound frames into `[String: Any]` and switches on the
///    "type" key, which keeps unknown or future frame types harmless.
enum PacketType: String {
    // Android -> Mac
    case sms
    case smsHistory = "sms_history"
    case smsHistoryDone = "sms_history_done"
    case smsThreads = "sms_threads"
    case smsReadState = "sms_read_state"
    case smsTruncated = "sms_truncated"
    case incomingCall = "incoming_call"
    case notification
    case notifRemoved = "notif_removed"
    case notifStatus = "notif_status"
    case clipboard
    case fileStart = "file_start"
    case fileEnd = "file_end"
    case fileProgress = "file_progress"
    case handoff
    case handoffFromAndroid = "handoff_from_android"
    case handoffToAndroid = "handoff_to_android"
    case pairOk = "pair_ok"
    case pairConfirmed = "pair_confirmed"
    case status
    case videoFormat = "video_format"
    case videoRotation = "video_rotation"
    case audioConfig = "audio_config"
    case audioStart = "audio_start"
    case audioStop = "audio_stop"
    case callState = "call_state"
    case callEnded = "call_ended"
    case contact
    case contactsDone = "contacts_done"
    case callLog = "call_log"
    case callLogDone = "call_log_done"
    case mirrorPermissionNeeded = "mirror_permission_needed"
    case dexUnavailable = "dex_unavailable"
    case webcamCameras = "webcam_cameras"
    case webcamFormat = "webcam_format"
    case webcamAudioConfig = "webcam_audio_config"
    case webcamStopped = "webcam_stopped"
    case webcamPaused = "webcam_paused"
    case webcamResumed = "webcam_resumed"
    case webcamError = "webcam_error"
    case webcamRotation = "webcam_rotation"
    case dragFilesResolved = "drag_files_resolved"
    case battery = "battery"
    case linkPong = "link_pong"

    // Mac -> Android
    case sendSms = "send_sms"
    case syncSms = "sync_sms"
    case syncSmsThread = "sync_sms_thread"
    case smsMarkRead = "sms_mark_read"
    case syncContacts = "sync_contacts"
    case callAction = "call_action"
    case dialOut = "dial_out"
    case notifAction = "notif_action"
    case syncNotifications = "sync_notifications"
    case openNotifSettings = "open_notif_settings"
    case input
    case mirrorControl = "mirror_control"
    case mirrorStart = "mirror_start"
    case dexHint = "dex_hint"
    case dexToggle = "dex_toggle"
    case dragFileRequest = "drag_file_request"
    case dragFileBox = "drag_file_box"
    case webcamStart = "webcam_start"
    case webcamStop = "webcam_stop"
    case webcamSelect = "webcam_select"
    case webcamQuality = "webcam_quality"
    case webcamMic = "webcam_mic"
    case webcamTorch = "webcam_torch"
    case webcamZoom = "webcam_zoom"
    case fileChunk = "file_chunk"
    case fileRequest = "file_request"
    case pair
    case auth
    case unpair
    case macStatus = "mac_status"
    case setFeature = "set_feature"
    case castState = "cast_state"
    case pickFileToMac = "pick_file_to_mac"
    case linkPing = "link_ping"
    case rtcOffer = "rtc_offer"
    case rtcAnswer = "rtc_answer"
    case rtcCandidate = "rtc_candidate"
}

enum Packet {

    /// Encodes any Codable payload as a JSON object carrying its "type".
    static func encode<T: Encodable>(type: PacketType, payload: T) -> Data? {
        var object: [String: Any] = ["type": type.rawValue]
        guard let data = try? JSONEncoder().encode(payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        object.merge(json) { _, new in new }
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// Convenience for frames that are just a handful of string/number fields.
    static func encode(type: PacketType, fields: [String: Any]) -> Data? {
        var object = fields
        object["type"] = type.rawValue
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func string(_ json: [String: Any], _ key: String) -> String {
        if let value = json[key] as? String { return value }
        if let number = json[key] as? NSNumber { return number.stringValue }
        return ""
    }

    static func double(_ json: [String: Any], _ key: String) -> Double {
        (json[key] as? NSNumber)?.doubleValue ?? 0
    }

    static func int64(_ json: [String: Any], _ key: String) -> Int64 {
        (json[key] as? NSNumber)?.int64Value ?? 0
    }

    static func type(_ json: [String: Any]) -> String {
        json["type"] as? String ?? ""
    }
}

/// Inbound frames arrive as raw JSON; this turns them into something switchable.
enum PacketRouter {
    static func parse(_ data: Data) -> [String: Any]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }
}
