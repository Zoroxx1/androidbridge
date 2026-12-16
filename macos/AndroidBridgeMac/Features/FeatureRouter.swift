import AppKit
import Foundation
import UserNotifications

/// Observable Handoff state for MenuBarView.
@MainActor
final class HandoffState: ObservableObject {
    static let shared = HandoffState()

    @Published var lastURL: String = ""
    @Published var lastTitle: String = ""

    private init() {}
}

enum FeatureToggle {
    static let smsKey = "sms"
    static let callsKey = "calls"
    static let notificationsKey = "notifications"
    static let clipboardKey = "clipboard"
    static let filesKey = "files"
    static let screenMirrorKey = "screen_mirror"
    static let webcamKey = "webcam"

    private static func value(_ key: String, default defaultValue: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? defaultValue
    }

    static var sms: Bool { value(smsKey, default: true) }
    static var calls: Bool { value(callsKey, default: true) }
    static var notifications: Bool { value(notificationsKey, default: true) }
    static var clipboard: Bool { value(clipboardKey, default: true) }
    static var files: Bool { value(filesKey, default: true) }
    static var screenMirror: Bool { value(screenMirrorKey, default: false) }
    static var webcam: Bool { value(webcamKey, default: true) }
}

/// Splits every inbound frame between the feature handlers.
enum FeatureRouter {

    private static let castPacerMagic = Data([0x4B, 0x50, 0x41, 0x30]) // "KPA0"
    private static let mirrorAudioMagic = Data([0x41, 0x55, 0x44, 0x30]) // "AUD0"
    private static let webcamAudioMagic = Data([0x57, 0x43, 0x41, 0x30]) // "WCA0"

    @MainActor
    static func activate() {
        ConnectionManager.shared.onPacket = { json in
            route(json)
        }
        ConnectionManager.shared.onBinary = { data in
            if data.count >= 4, data.prefix(4) == castPacerMagic {
                return
            }
            if data.count > 4, data.prefix(4) == webcamAudioMagic {
                WebcamReceiver.shared.receiveAudioFrame(Data(data.dropFirst(4)))
                return
            }
            if data.count > 5, data.first == 0x02 {
                WebcamReceiver.shared.receiveVideoFrame(data)
                return
            }
            if data.count > 4, data.prefix(4) == mirrorAudioMagic, ScreenMirrorWindow.shared.isStreaming {
                ScreenMirrorWindow.shared.receiveAudio(Data(data.dropFirst(4)))
                return
            }

            if CallHandler.isAudioActive && FeatureToggle.calls {
                CallHandler.receiveAudio(data)
            } else if FileTransfer.shared.isTransferring && FeatureToggle.files {
                FileTransfer.shared.append(data)
            } else if ScreenMirrorWindow.shared.isStreaming {
                ScreenMirrorWindow.shared.display(frame: data)
            } else if FeatureToggle.files {
                FileTransfer.shared.append(data)
            }
        }
    }

    @MainActor
    static func route(_ json: [String: Any]) {
        switch Packet.type(json) {

        // Contacts & Call Log --------------------------------------------
        case PacketType.contact.rawValue:
            ContactsStore.shared.handleContact(json)

        case PacketType.contactsDone.rawValue:
            ContactsStore.shared.handleContactsDone()

        case PacketType.callLog.rawValue:
            ContactsStore.shared.handleCallLog(json)

        case PacketType.callLogDone.rawValue:
            ContactsStore.shared.handleCallLogDone()

        // SMS ------------------------------------------------------------
        case PacketType.sms.rawValue:
            guard FeatureToggle.sms else { return }
            let from = Packet.string(json, "from")
            let contactName = Packet.string(json, "contact_name")
            let threadId = Packet.int64(json, "thread_id")
            let isRead = (json["read"] as? Bool) ?? false
            ConnectionManager.shared.recordActivity("SMS · \(contactName.isEmpty ? from : contactName)")
            SmsStore.shared.receive(
                from: from,
                body: Packet.string(json, "body"),
                timestamp: Packet.int64(json, "timestamp"),
                outgoing: Packet.string(json, "direction") == "out",
                notify: true,
                contactName: contactName,
                threadId: threadId,
                read: isRead
            )

        case PacketType.smsThreads.rawValue:
            guard FeatureToggle.sms else { return }
            SmsStore.shared.applyThreads(json)

        case PacketType.smsReadState.rawValue:
            guard FeatureToggle.sms else { return }
            SmsStore.shared.applyReadState(json)

        case PacketType.smsTruncated.rawValue:
            guard FeatureToggle.sms else { return }
            SmsStore.shared.applyTruncated(json)

        case PacketType.smsHistory.rawValue:
            guard FeatureToggle.sms else { return }
            SmsStore.shared.receive(
                from: Packet.string(json, "from"),
                body: Packet.string(json, "body"),
                timestamp: Packet.int64(json, "timestamp"),
                outgoing: Packet.string(json, "direction") == "out",
                notify: false,
                contactName: Packet.string(json, "contact_name"),
                messageId: Packet.int64(json, "message_id"),
                threadId: Packet.int64(json, "thread_id"),
                read: (json["read"] as? Bool) ?? true
            )

        case PacketType.smsHistoryDone.rawValue:
            guard FeatureToggle.sms else { return }
            SmsStore.shared.sortConversations(threadId: Packet.int64(json, "thread_id"))

        // Calls ----------------------------------------------------------
        case PacketType.incomingCall.rawValue:
            guard FeatureToggle.calls else { return }
            CallHandler.handle(json)

        case PacketType.callState.rawValue:
            guard FeatureToggle.calls else { return }
            CallHandler.handleCallState(json)

        case PacketType.callEnded.rawValue:
            CallHandler.handleCallEnded()

        case PacketType.audioStart.rawValue:
            guard FeatureToggle.calls else { return }
            CallHandler.handleAudioStart()

        case PacketType.audioStop.rawValue:
            CallHandler.handleAudioStop(json)

        // Notifications ---------------------------------------------------
        case PacketType.notification.rawValue:
            guard FeatureToggle.notifications else { return }
            NotificationHandler.shared.handle(json)

        case PacketType.notifRemoved.rawValue:
            guard FeatureToggle.notifications else { return }
            NotificationHandler.shared.remove(id: Packet.string(json, "id"))

        case PacketType.notifStatus.rawValue:
            NotificationHandler.shared.handleStatus(json)

        // Clipboard -------------------------------------------------------
        case PacketType.clipboard.rawValue:
            guard FeatureToggle.clipboard else { return }
            ClipboardSync.shared.receive(json: json)

        // Files -----------------------------------------------------------
        case PacketType.fileStart.rawValue:
            guard FeatureToggle.files else { return }
            FileTransfer.shared.begin(json: json)

        case PacketType.fileEnd.rawValue:
            guard FeatureToggle.files else { return }
            FileTransfer.shared.finish(json: json)

        case PacketType.fileProgress.rawValue:
            break

        // Screen mirror ----------------------------------------------------
        case PacketType.videoFormat.rawValue:
            guard FeatureToggle.screenMirror else { return }
            ScreenMirrorWindow.shared.applyFormat(json)

        case PacketType.videoRotation.rawValue:
            guard FeatureToggle.screenMirror else { return }
            ScreenMirrorWindow.shared.applyRotation(json)

        case PacketType.mirrorPermissionNeeded.rawValue:
            ScreenMirrorWindow.shared.handlePermissionNeeded()

        case PacketType.dexUnavailable.rawValue:
            ScreenMirrorWindow.shared.handleDexUnavailable()

        case PacketType.audioConfig.rawValue:
            guard FeatureToggle.screenMirror else { return }
            ScreenMirrorWindow.shared.configureAudio(json)

        // Webcam -----------------------------------------------------------
        case PacketType.webcamCameras.rawValue:
            WebcamReceiver.shared.handleCameras(json)

        case PacketType.webcamFormat.rawValue:
            WebcamReceiver.shared.handleFormat(json)

        case PacketType.webcamAudioConfig.rawValue:
            WebcamReceiver.shared.handleAudioConfig(json)

        case PacketType.webcamStopped.rawValue:
            WebcamReceiver.shared.handleStopped()

        case PacketType.webcamPaused.rawValue:
            WebcamReceiver.shared.handlePaused(json)

        case PacketType.webcamResumed.rawValue:
            WebcamReceiver.shared.handleResumed()

        case PacketType.webcamError.rawValue:
            WebcamReceiver.shared.handleError(json)

        case PacketType.webcamRotation.rawValue:
            WebcamReceiver.shared.handleRotation(json)

        // WebRTC signalling ------------------------------------------------
        case PacketType.rtcOffer.rawValue,
             PacketType.rtcAnswer.rawValue,
             PacketType.rtcCandidate.rawValue:
            ConnectionManager.shared.handle(json)

        // Handoff ----------------------------------------------------------
        case PacketType.handoff.rawValue, PacketType.handoffFromAndroid.rawValue:
            HandoffHandler.shared.handleFromAndroid(json)

        // Phone battery telemetry ------------------------------------------
        case PacketType.battery.rawValue:
            BatteryStore.shared.update(from: json)

        default:
            break
        }
    }
}
