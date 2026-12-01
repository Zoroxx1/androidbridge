import AppKit
import AVFoundation
import CoreMedia
import CoreMediaIO
import CoreVideo
import Darwin
import Foundation
import UserNotifications
import VideoToolbox

@_silgen_name("shm_open")
private func c_shm_open(_ name: UnsafePointer<CChar>, _ oflag: Int32, _ mode: mode_t) -> Int32

struct WebcamCameraOption: Identifiable, Equatable {
    let id: String
    let label: String
    let facing: String

    var shortLabel: String {
        switch facing {
        case "front": return "Front"
        case "rear": return "Rear"
        case "rear_ultra": return "Ultra"
        case "rear_tele": return "Tele"
        default: return label
        }
    }
}

private struct SharedCameraHeader {
    var magic: UInt32
    var sequence: UInt64
    var width: UInt32
    var height: UInt32
    var yBytesPerRow: UInt32
    var uvBytesPerRow: UInt32
    var yByteCount: UInt32
    var uvByteCount: UInt32
}

/// Receives H.264 webcam video (prefix 0x02) + PCM mic audio ("WCA0") from Android,
/// decodes NV12 frames into `/androidbridge_camera` POSIX shared memory for the
/// CoreMediaIO DAL plugin, drives the live preview layer, and manages DAL plugin install.
@MainActor
final class WebcamReceiver: ObservableObject {

    enum DriverStatus: Equatable {
        case ready
        case installing
        case notInstalled
        case declined
    }

    static let shared = WebcamReceiver()

    static let pluginInstallPath = "/Library/CoreMediaIO/Plug-Ins/DAL/AndroidBridgeCamera.plugin"
    private static let installedVersionKey = "installedCameraPluginVersion"
    private static let declinedKey = "pluginInstallDeclined"
    private static let sharedMemoryName = "/androidbridge_camera"
    private static let sharedMemorySize = 8 * 1024 * 1024
    private static let sharedMagic: UInt32 = 0x4142434D // "ABCM"

    @Published private(set) var isStreaming: Bool = false
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var cameras: [WebcamCameraOption] = []
    @Published var selectedCameraID: String = ""
    @Published private(set) var rotationDegrees: Int = 0
    @Published private(set) var errorBanner: String = ""
    @Published private(set) var driverStatus: DriverStatus = .notInstalled

    /// Attached by WebcamControlPanel for live 16:9 preview.
    weak var previewLayer: AVSampleBufferDisplayLayer?
    /// Attached by WebcamFeedWindow for full-bleed 1280x720 OBS capture.
    weak var feedLayer: AVSampleBufferDisplayLayer?

    var isOBSInstalled: Bool {
        FileManager.default.fileExists(atPath: "/Applications/OBS.app")
    }

    private var formatDescription: CMVideoFormatDescription?
    private var decompressionSession: VTDecompressionSession?
    private var decoderReady = false

    private var audioEngine: AVAudioEngine?
    private var audioPlayerNode: AVAudioPlayerNode?
    private var audioFormat: AVAudioFormat?

    private var shmFD: Int32 = -1
    private var shmPtr: UnsafeMutableRawPointer?
    private var frameSequence: UInt64 = 0

    private init() {
        refreshDriverStatus()
        openSharedMemoryIfNeeded()
    }

    // ------------------------------------------------------------- DAL plugin install

    func refreshDriverStatus() {
        let installed = FileManager.default.fileExists(atPath: Self.pluginInstallPath)
        if installed {
            driverStatus = .ready
        } else if UserDefaults.standard.bool(forKey: Self.declinedKey) {
            driverStatus = .declined
        } else {
            driverStatus = .notInstalled
        }
    }

    func installPluginIfNeeded(force: Bool) {
        guard let bundledURL = Bundle.main.url(forResource: "AndroidBridgeCamera", withExtension: "plugin") else {
            refreshDriverStatus()
            return
        }

        let bundledVersion = Self.bundleVersion(at: bundledURL) ?? "1"
        let destURL = URL(fileURLWithPath: Self.pluginInstallPath)
        let installedExists = FileManager.default.fileExists(atPath: Self.pluginInstallPath)
        let installedVersion = Self.bundleVersion(at: destURL)
            ?? UserDefaults.standard.string(forKey: Self.installedVersionKey)

        if !force && installedExists && installedVersion == bundledVersion {
            driverStatus = .ready
            return
        }

        if !force && UserDefaults.standard.bool(forKey: Self.declinedKey) {
            driverStatus = .declined
            return
        }

        driverStatus = .installing
        let srcPath = bundledURL.path
        let dstPath = Self.pluginInstallPath

        DispatchQueue.global(qos: .userInitiated).async {
            let scriptSource = """
            do shell script "mkdir -p '/Library/CoreMediaIO/Plug-Ins/DAL' && rm -rf '\(dstPath)' && cp -R '\(srcPath)' '\(dstPath)' && chmod -R 755 '\(dstPath)'" with prompt "AndroidBridge needs to install a camera driver" with administrator privileges
            """
            var errorDict: NSDictionary?
            let script = NSAppleScript(source: scriptSource)
            _ = script?.executeAndReturnError(&errorDict)

            let succeeded = (errorDict == nil) && FileManager.default.fileExists(atPath: dstPath)
            Task { @MainActor in
                if succeeded {
                    UserDefaults.standard.set(bundledVersion, forKey: Self.installedVersionKey)
                    UserDefaults.standard.set(false, forKey: Self.declinedKey)
                    self.driverStatus = .ready
                    CMIOObjectShow(CMIOObjectID(1))
                    Self.postNotification(
                        title: "AndroidBridge Camera Installed",
                        body: "Restart Zoom/Meet to see AndroidBridge Camera in the camera list."
                    )
                } else {
                    UserDefaults.standard.set(true, forKey: Self.declinedKey)
                    self.driverStatus = .declined
                }
            }
        }
    }

    private static func bundleVersion(at url: URL) -> String? {
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        guard let dict = NSDictionary(contentsOf: plistURL) else { return nil }
        return dict["CFBundleVersion"] as? String
    }

    // ------------------------------------------------------------- outbound commands

    func startWebcam() {
        errorBanner = ""
        ConnectionManager.shared.send(type: .webcamStart)
    }

    func stopWebcam() {
        ConnectionManager.shared.send(type: .webcamStop)
        handleStopped()
    }

    func selectCamera(id: String) {
        selectedCameraID = id
        ConnectionManager.shared.send(type: .webcamSelect, fields: ["cameraId": id])
    }

    func setQuality(mode: String) {
        UserDefaults.standard.set(mode, forKey: "webcam_quality")
        ConnectionManager.shared.send(type: .webcamQuality, fields: ["mode": mode])
    }

    func setMic(enabled: Bool) {
        ConnectionManager.shared.send(type: .webcamMic, fields: ["enabled": enabled])
    }

    func setTorch(enabled: Bool) {
        ConnectionManager.shared.send(type: .webcamTorch, fields: ["enabled": enabled])
    }

    func setZoom(level: Double) {
        ConnectionManager.shared.send(type: .webcamZoom, fields: ["level": level])
    }

    // ------------------------------------------------------------- inbound JSON

    func handleCameras(_ json: [String: Any]) {
        guard let raw = json["cameras"] as? [[String: Any]] else { return }
        cameras = raw.compactMap { item in
            let id = Packet.string(item, "id")
            let label = Packet.string(item, "label")
            let facing = Packet.string(item, "facing")
            guard !id.isEmpty else { return nil }
            return WebcamCameraOption(id: id, label: label, facing: facing)
        }
        if selectedCameraID.isEmpty, let first = cameras.first(where: { $0.facing == "rear" }) ?? cameras.first {
            selectedCameraID = first.id
        }
        WebcamControlPanel.shared.syncFromReceiver()
        WebcamFeedWindow.shared.syncFromReceiver()
    }

    func handleFormat(_ json: [String: Any]) {
        let spsData = Data(base64Encoded: Packet.string(json, "sps")) ?? Data()
        let ppsData = Data(base64Encoded: Packet.string(json, "pps")) ?? Data()
        var sps = [UInt8](spsData)
        var pps = [UInt8](ppsData)
        stripStartCode(&sps)
        stripStartCode(&pps)
        guard !sps.isEmpty, !pps.isEmpty else { return }

        var descOut: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBufferPointer { spsBuf in
            pps.withUnsafeBufferPointer { ppsBuf in
                guard let spsPtr = spsBuf.baseAddress, let ppsPtr = ppsBuf.baseAddress else { return -1 }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes = [spsBuf.count, ppsBuf.count]
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { szBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: szBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &descOut
                        )
                    }
                }
            }
        }
        guard status == noErr, let desc = descOut else {
            NSLog("AndroidBridge: webcam format description failed (\(status))")
            return
        }

        formatDescription = desc
        rebuildDecompressionSession(for: desc)
        decoderReady = true

        let wasStreaming = isStreaming
        isStreaming = true
        isPaused = false
        errorBanner = ""
        if !wasStreaming {
            Self.postNotification(
                title: "AndroidBridge Webcam Live",
                body: "AndroidBridge Webcam is live — open OBS and start Virtual Camera to use in WhatsApp."
            )
        }
        WebcamControlPanel.shared.syncFromReceiver()
        WebcamFeedWindow.shared.syncFromReceiver()
    }

    func handleAudioConfig(_ json: [String: Any]) {
        let rate = Packet.double(json, "sampleRate")
        let channels = AVAudioChannelCount(max(Packet.int64(json, "channels"), 1))
        startAudioPlayback(sampleRate: rate > 0 ? rate : 44_100, channels: channels)
    }

    func handlePaused(_ json: [String: Any]) {
        isPaused = true
        let reason = Packet.string(json, "reason")
        if reason == "call" {
            errorBanner = "Webcam paused during phone call"
        }
        WebcamControlPanel.shared.syncFromReceiver()
        WebcamFeedWindow.shared.syncFromReceiver()
    }

    func handleResumed() {
        isPaused = false
        errorBanner = ""
        WebcamControlPanel.shared.syncFromReceiver()
        WebcamFeedWindow.shared.syncFromReceiver()
    }

    func handleRotation(_ json: [String: Any]) {
        rotationDegrees = Int(Packet.int64(json, "degrees"))
        WebcamControlPanel.shared.applyPreviewRotation(degrees: rotationDegrees)
        WebcamFeedWindow.shared.applyRotation(degrees: rotationDegrees)
    }

    func handleError(_ json: [String: Any]) {
        let reason = Packet.string(json, "reason")
        switch reason {
        case "camera_taken":
            errorBanner = "Camera was taken by another app on your phone."
            Self.postNotification(title: "Webcam Interrupted", body: errorBanner)
        case "low_battery":
            errorBanner = "Phone battery critically low (<5%) — webcam stopped."
            Self.postNotification(title: "Webcam Stopped", body: errorBanner)
            handleStopped()
        case "mirror_active":
            errorBanner = "Stop screen mirror first."
        default:
            errorBanner = "Webcam error: \(reason)"
        }
        WebcamControlPanel.shared.syncFromReceiver()
        WebcamFeedWindow.shared.syncFromReceiver()

        let alert = NSAlert()
        alert.messageText = "AndroidBridge Webcam"
        alert.informativeText = errorBanner
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func handleStopped() {
        decoderReady = false
        isStreaming = false
        isPaused = false
        stopAudioPlayback()
        clearSharedMemory()
        if let session = decompressionSession {
            VTDecompressionSessionInvalidate(session)
            decompressionSession = nil
        }
        formatDescription = nil
        WebcamControlPanel.shared.syncFromReceiver()
        WebcamFeedWindow.shared.syncFromReceiver()
    }

    // ------------------------------------------------------------- binary video & audio

    /// Receives binary frame with prefix byte `0x02` + `[len:4 BE]` + Annex-B H.264 access unit.
    func receiveVideoFrame(_ data: Data) {
        guard decoderReady, !isPaused, data.count > 5, let desc = formatDescription else { return }
        let declaredLength = Int(data[1]) << 24 | Int(data[2]) << 16 | Int(data[3]) << 8 | Int(data[4])
        guard declaredLength > 0, declaredLength <= data.count - 5 else { return }

        let accessUnit = Data(data[5..<(5 + declaredLength)])
        let avcc = annexBToAVCC(accessUnit)
        guard !avcc.isEmpty else { return }

        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let buffer = blockBuffer else { return }

        status = avcc.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: buffer, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard status == noErr else { return }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = avcc.count
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: buffer,
            formatDescription: desc,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sample = sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                first,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        if let layer = previewLayer, layer.isReadyForMoreMediaData {
            layer.enqueue(sample)
        }
        if let layer = feedLayer, layer.isReadyForMoreMediaData {
            layer.enqueue(sample)
        }

        decodeToSharedMemory(sample)
    }

    func receiveAudioFrame(_ pcmData: Data) {
        if audioPlayerNode == nil {
            startAudioPlayback(sampleRate: 44_100, channels: 2)
        }
        guard let player = audioPlayerNode, let format = audioFormat else { return }
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return }
        let frameCount = AVAudioFrameCount(pcmData.count / bytesPerFrame)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
        buffer.frameLength = frameCount
        let audioBuffer = buffer.audioBufferList.pointee.mBuffers
        guard let dst = audioBuffer.mData else { return }
        let copyLen = min(pcmData.count, Int(audioBuffer.mDataByteSize))
        pcmData.withUnsafeBytes { raw in
            guard let src = raw.baseAddress else { return }
            memcpy(dst, src, copyLen)
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
    }

    // ------------------------------------------------------------- VideoToolbox -> Shared Memory

    private func rebuildDecompressionSession(for description: CMVideoFormatDescription) {
        if let old = decompressionSession {
            VTDecompressionSessionInvalidate(old)
            decompressionSession = nil
        }
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: description,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        if status == noErr {
            decompressionSession = session
        }
    }

    private final class SendablePixelBox: @unchecked Sendable {
        let buffer: CVPixelBuffer
        init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
    }

    private func decodeToSharedMemory(_ sample: CMSampleBuffer) {
        guard let session = decompressionSession else { return }
        var infoFlags = VTDecodeInfoFlags()
        VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard status == noErr, let pb = imageBuffer else { return }
            let box = SendablePixelBox(pb)
            Task { @MainActor in
                self?.writeNV12ToSharedMemory(box.buffer)
            }
        }
    }

    private func openSharedMemoryIfNeeded() {
        guard shmPtr == nil else { return }
        let fd = c_shm_open(Self.sharedMemoryName, O_CREAT | O_RDWR, 0o666)
        guard fd >= 0 else { return }
        _ = ftruncate(fd, off_t(Self.sharedMemorySize))
        let ptr = mmap(nil, Self.sharedMemorySize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        if ptr == MAP_FAILED {
            close(fd)
            return
        }
        shmFD = fd
        shmPtr = ptr
    }

    private func writeNV12ToSharedMemory(_ pixelBuffer: CVPixelBuffer) {
        openSharedMemoryIfNeeded()
        guard let base = shmPtr else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let yBytes = yStride * height
        let uvBytes = uvStride * (height / 2)
        let headerSize = MemoryLayout<SharedCameraHeader>.stride
        guard headerSize + yBytes + uvBytes <= Self.sharedMemorySize,
              let ySrc = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvSrc = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
            return
        }

        let yDst = base.advanced(by: headerSize)
        let uvDst = yDst.advanced(by: yBytes)
        memcpy(yDst, ySrc, yBytes)
        memcpy(uvDst, uvSrc, uvBytes)

        frameSequence += 1
        let header = SharedCameraHeader(
            magic: Self.sharedMagic,
            sequence: frameSequence,
            width: UInt32(width),
            height: UInt32(height),
            yBytesPerRow: UInt32(yStride),
            uvBytesPerRow: UInt32(uvStride),
            yByteCount: UInt32(yBytes),
            uvByteCount: UInt32(uvBytes)
        )
        base.storeBytes(of: header, as: SharedCameraHeader.self)
    }

    private func clearSharedMemory() {
        guard let base = shmPtr else { return }
        let zeroHeader = SharedCameraHeader(
            magic: 0, sequence: 0, width: 0, height: 0,
            yBytesPerRow: 0, uvBytesPerRow: 0, yByteCount: 0, uvByteCount: 0
        )
        base.storeBytes(of: zeroHeader, as: SharedCameraHeader.self)
    }

    // ------------------------------------------------------------- audio playback

    private func startAudioPlayback(sampleRate: Double, channels: AVAudioChannelCount) {
        stopAudioPlayback()
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: true
        ) else { return }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            player.play()
            audioEngine = engine
            audioPlayerNode = player
            audioFormat = format
        } catch {
            NSLog("AndroidBridge: webcam audio engine failed: \(error.localizedDescription)")
        }
    }

    private func stopAudioPlayback() {
        audioPlayerNode?.stop()
        audioEngine?.stop()
        audioPlayerNode = nil
        audioEngine = nil
        audioFormat = nil
    }

    // ------------------------------------------------------------- helpers

    private static func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let req = UNNotificationRequest(identifier: "webcam-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    private func annexBToAVCC(_ data: Data) -> Data {
        var nalus: [Data] = []
        var current = Data()
        var index = 0
        var sawStartCode = false

        while index < data.count {
            if index + 3 < data.count,
               data[index] == 0, data[index + 1] == 0, data[index + 2] == 0, data[index + 3] == 1 {
                if !current.isEmpty { nalus.append(current) }
                current = Data()
                sawStartCode = true
                index += 4
            } else if index + 2 < data.count,
                      data[index] == 0, data[index + 1] == 0, data[index + 2] == 1 {
                if !current.isEmpty { nalus.append(current) }
                current = Data()
                sawStartCode = true
                index += 3
            } else {
                current.append(data[index])
                index += 1
            }
        }
        if !current.isEmpty { nalus.append(current) }
        guard sawStartCode else { return data }

        var out = Data()
        for nalu in nalus where !nalu.isEmpty {
            var length = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(nalu)
        }
        return out
    }

    private func stripStartCode(_ nal: inout [UInt8]) {
        while nal.count > 4, nal[0] == 0, nal[1] == 0, nal[2] == 0, nal[3] == 1 {
            nal.removeFirst(4)
        }
        while nal.count > 3, nal[0] == 0, nal[1] == 0, nal[2] == 1 {
            nal.removeFirst(3)
        }
    }
}
