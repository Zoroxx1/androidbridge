import Foundation
import WebRTC

/// The second discovery lane: a WebRTC data channel over Google's free STUN server.
///
/// The Mac is always the offerer — it is the client — which removes SDP glare and
/// keeps the state machine trivial. SDP and ICE frames ride the same TLS socket the
/// mDNS lane established, so there is no signalling server anywhere in the product.
final class WebRtcManager: NSObject, @unchecked Sendable {

    static let stunServer = "stun:stun.l.google.com:19302"
    static let channelLabel = "bridge"

    var onStateChange: ((Bool) -> Void)?
    var onPacket: (([String: Any]) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onSendSignaling: ((String) -> Void)?

    private var factory: RTCPeerConnectionFactory?
    private var peerConnection: RTCPeerConnection?
    private var dataChannel: RTCDataChannel?
    private var started = false

    private static let sslLock = NSLock()
    private nonisolated(unsafe) static var sslInitialized = false

    func start() {
        guard !started else { return }
        started = true

        // RTCInitializeSSL must be called exactly once per process; guard against
        // multiple WebRtcManager instances calling it on every start/restart.
        Self.sslLock.lock()
        if !Self.sslInitialized {
            RTCInitializeSSL()
            Self.sslInitialized = true
        }
        Self.sslLock.unlock()
        // No video codec factories — this lane only uses a DataChannel, so creating
        // encoder/decoder factories wastes memory and CPU.
        factory = RTCPeerConnectionFactory()

        let configuration = RTCConfiguration()
        configuration.iceServers = [RTCIceServer(urlStrings: [Self.stunServer])]
        configuration.sdpSemantics = .unifiedPlan
        configuration.continualGatheringPolicy = .gatherOnce

        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: ["DtlsSrtKeyAgreement": "true"]
        )

        peerConnection = factory?.peerConnection(
            with: configuration,
            constraints: constraints,
            delegate: self
        )

        // The offerer owns the data channel.
        dataChannel = peerConnection?.dataChannel(
            forLabel: Self.channelLabel,
            configuration: RTCDataChannelConfiguration()
        )
        dataChannel?.delegate = self

        createOffer()
    }

    func stop() {
        guard started else { return }
        started = false
        dataChannel?.close()
        dataChannel = nil
        peerConnection?.close()
        peerConnection = nil
        factory = nil
        // Only clean up SSL if we were the ones who initialized it.
        Self.sslLock.lock()
        if Self.sslInitialized {
            RTCCleanupSSL()
            Self.sslInitialized = false
        }
        Self.sslLock.unlock()
    }

    func isOpen() -> Bool {
        dataChannel?.readyState == .open
    }

    /// Re-issues the offer once the TLS socket is up: SDP rides that socket, so an
    /// offer created before it existed could not have been delivered.
    func restartIfIdle() {
        guard started, let peerConnection else { return }
        guard peerConnection.signalingState == .stable else { return }
        createOffer()
    }

    /// Sends one payload frame over the data channel.
    func send(data: Data, binary: Bool) -> Bool {
        guard let channel = dataChannel, channel.readyState == .open else { return false }
        return channel.sendData(RTCDataBuffer(data: data, isBinary: binary))
    }

    /// Feed every rtc_* frame arriving on the socket in here.
    func handle(_ json: [String: Any]) {
        switch Packet.type(json) {
        case PacketType.rtcAnswer.rawValue:
            let sdp = Packet.string(json, "sdp")
            guard !sdp.isEmpty else { return }
            let description = RTCSessionDescription(type: .answer, sdp: sdp)
            peerConnection?.setRemoteDescription(description) { _ in }

        case PacketType.rtcCandidate.rawValue:
            let candidate = RTCIceCandidate(
                sdp: Packet.string(json, "candidate"),
                sdpMLineIndex: Int32(Packet.double(json, "mline")),
                sdpMid: Packet.string(json, "mid")
            )
            peerConnection?.add(candidate) { _ in }

        default:
            break
        }
    }

    private func createOffer() {
        guard let peerConnection else { return }
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: ["OfferToReceiveAudio": "false"],
            optionalConstraints: nil
        )
        peerConnection.offer(for: constraints) { [weak self] sdp, error in
            guard let self, let sdp, error == nil else { return }
            self.peerConnection?.setLocalDescription(sdp) { [weak self] _ in
                guard let self else { return }
                self.onSendSignaling?(
                    self.json(type: PacketType.rtcOffer.rawValue, fields: ["sdp": sdp.sdp])
                )
            }
        }
    }

    private func json(type: String, fields: [String: Any]) -> String {
        var object = fields
        object["type"] = type
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: - RTCPeerConnectionDelegate

extension WebRtcManager: RTCPeerConnectionDelegate {

    // Required by the protocol: signalling state, renegotiation, and stream
    // add/remove. UNIFIED_PLAN does not use streams, so both stream callbacks are
    // no-ops — they still must exist for the conformance to compile.

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {
        // Renegotiation is driven only by the offerer; nothing to do here.
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didChange stateChanged: RTCSignalingState
    ) {
        // Offer/answer progress is handled in the completion blocks.
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didAdd stream: RTCMediaStream
    ) {
        // UNIFIED_PLAN: streams are not used.
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didRemove stream: RTCMediaStream
    ) {
        // UNIFIED_PLAN: streams are not used.
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCPeerConnectionState) {
        switch stateChanged {
        case .failed, .closed, .disconnected:
            onStateChange?(false)
        default:
            break
        }
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didChange newState: RTCIceConnectionState
    ) {
        switch newState {
        case .failed, .disconnected, .closed:
            onStateChange?(false)
        default:
            break
        }
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didChange newState: RTCIceGatheringState
    ) {
        // Trickle ICE makes gathering state informational only.
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didGenerate candidate: RTCIceCandidate
    ) {
        onSendSignaling?(
            json(
                type: PacketType.rtcCandidate.rawValue,
                fields: [
                    "mid": candidate.sdpMid ?? "",
                    "mline": candidate.sdpMLineIndex,
                    "candidate": candidate.sdp,
                ]
            )
        )
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didRemove candidates: [RTCIceCandidate]
    ) {
        // Candidates are never withdrawn while gathering continuously.
    }

    func peerConnection(
        _ peerConnection: RTCPeerConnection,
        didOpen dataChannel: RTCDataChannel
    ) {
        dataChannel.delegate = self
        self.dataChannel = dataChannel
    }
}

// MARK: - RTCDataChannelDelegate

extension WebRtcManager: RTCDataChannelDelegate {

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        onStateChange?(dataChannel.readyState == .open)
    }

    func dataChannel(
        _ dataChannel: RTCDataChannel,
        didReceiveMessageWith buffer: RTCDataBuffer
    ) {
        if buffer.isBinary {
            onBinary?(buffer.data)
        } else if let json = PacketRouter.parse(buffer.data) {
            onPacket?(json)
        }
    }
}
