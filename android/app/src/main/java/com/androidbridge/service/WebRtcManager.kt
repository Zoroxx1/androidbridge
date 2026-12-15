package com.androidbridge.service

import android.content.Context
import android.util.Log
import com.androidbridge.shared.Packet
import com.google.gson.JsonObject
import org.webrtc.DataChannel
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RtpReceiver
import org.webrtc.SessionDescription
import java.nio.ByteBuffer
import java.util.Collections
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * WebRTC lane of the discovery race — started at the same instant as mDNS (Rule 3),
 * never after it. Uses Google's free STUN server for candidate discovery and a
 * DataChannel (not a video channel) for payload traffic.
 *
 * SIGNALING, and the honest constraint behind it: SDP and ICE must reach the peer
 * somehow. The spec forbids a relay or signalling server, so every rtc_offer /
 * rtc_answer / rtc_candidate frame rides the same TLS WebSocket that mDNS discovers
 * (available within ~2 s on any shared network, including a phone hotspot). When no
 * socket is up the frames queue (bounded) and the Mac re-offers on its retry cadence.
 * No address is ever hardcoded: everything is resolved through mDNS or STUN.
 *
 * The Mac is always the offerer (it is the client); this side answers, which removes
 * SDP glare entirely and keeps the state machine small enough to be provably correct.
 */
class WebRtcManager(
    context: Context,
    private val sendSignaling: (String) -> Unit,
    private val onLinkUp: (String) -> Unit,
    private val onFrame: (ByteArray, Boolean) -> Unit,
) {
    companion object {
        const val STUN_SERVER = "stun:stun.l.google.com:19302"
        const val CHANNEL_LABEL = "bridge"
        private const val TAG = "AndroidBridge/webrtc"
    }

    private val appContext = context.applicationContext
    private val executor = Executors.newSingleThreadExecutor()
    private val started = AtomicBoolean(false)

    @Volatile
    private var factory: PeerConnectionFactory? = null

    @Volatile
    private var peerConnection: PeerConnection? = null

    @Volatile
    private var dataChannel: DataChannel? = null

    @Volatile
    private var remoteDescriptionSet = false
    /** Guarded by the executor thread; accessed from stop() only via executor. */
    private val queuedRemoteCandidates = Collections.synchronizedList(mutableListOf<IceCandidate>())

    @Volatile
    private var channelOpen = false

    // -------------------------------------------------------------- lifecycle

    /** Creates the factory and the answering PeerConnection. Idempotent. */
    fun start() {
        if (!started.compareAndSet(false, true)) return
        executor.execute {
            try {
                if (factory == null) {
                    PeerConnectionFactory.initialize(
                        PeerConnectionFactory.InitializationOptions.builder(appContext)
                            .createInitializationOptions(),
                    )
                    factory = PeerConnectionFactory.builder().createPeerConnectionFactory()
                }
                val config = PeerConnection.RTCConfiguration(
                    listOf(PeerConnection.IceServer.builder(STUN_SERVER).createIceServer()),
                ).apply {
                    sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
                    continualGatheringPolicy =
                        PeerConnection.ContinualGatheringPolicy.GATHER_ONCE
                }
                peerConnection = factory?.createPeerConnection(config, observer)
                Log.i(TAG, "peer connection created, waiting for offer")
            } catch (t: Throwable) {
                Log.w(TAG, "start failed: ${t.message}")
                started.set(false)
            }
        }
    }

    /** Tears the lane down so it can be rebuilt on the next service start. */
    fun stop() {
        if (!started.compareAndSet(true, false)) return
        executor.execute {
            try {
                dataChannel?.unregisterObserver()
                dataChannel?.close()
                dataChannel = null
                peerConnection?.dispose()
                peerConnection = null
                factory?.dispose()
                factory = null
            } catch (t: Throwable) {
                Log.w(TAG, "stop: ${t.message}")
            }
            channelOpen = false
            remoteDescriptionSet = false
            queuedRemoteCandidates.clear()
        }
    }

    fun isOpen(): Boolean = channelOpen

    // ------------------------------------------------------------- signaling

    /** Feed every rtc_* frame from ConnectionManager in here. */
    fun handleSignaling(json: JsonObject) {
        executor.execute {
            try {
                when (Packet.type(json)) {
                    "rtc_offer" -> onRemoteOffer(Packet.string(json, "sdp"))
                    "rtc_answer" -> onRemoteAnswer(Packet.string(json, "sdp"))
                    "rtc_candidate" -> onRemoteCandidate(
                        mid = Packet.string(json, "mid"),
                        mline = Packet.int(json, "mline"),
                        candidate = Packet.string(json, "candidate"),
                    )
                }
            } catch (t: Throwable) {
                Log.w(TAG, "signaling failed: ${t.message}")
            }
        }
    }

    private fun onRemoteOffer(sdp: String) {
        val pc = peerConnection ?: return
        pc.setRemoteDescription(
            object : SimpleSdpObserver() {
                override fun onSetSuccess() {
                    remoteDescriptionSet = true
                    flushQueuedCandidates(pc)
                    createAnswer(pc)
                }

                override fun onSetFailure(error: String?) {
                    Log.w(TAG, "setRemoteDescription(offer) failed: $error")
                }
            },
            SessionDescription(SessionDescription.Type.OFFER, sdp),
        )
    }

    private fun createAnswer(pc: PeerConnection) {
        pc.createAnswer(
            object : SimpleSdpObserver() {
                override fun onCreateSuccess(desc: SessionDescription?) {
                    if (desc == null) return
                    pc.setLocalDescription(SimpleSdpObserver(), desc)
                    sendSignaling(
                        Packet.build(
                            Packet.TYPE to "rtc_answer",
                            "sdp" to desc.description,
                        ),
                    )
                }

                override fun onCreateFailure(error: String?) {
                    Log.w(TAG, "createAnswer failed: $error")
                }
            },
            MediaConstraints(),
        )
    }

    private fun onRemoteAnswer(sdp: String) {
        peerConnection?.setRemoteDescription(
            object : SimpleSdpObserver() {
                override fun onSetSuccess() {
                    remoteDescriptionSet = true
                    flushQueuedCandidates(peerConnection ?: return)
                }

                override fun onSetFailure(error: String?) {
                    Log.w(TAG, "setRemoteDescription(answer) failed: $error")
                }
            },
            SessionDescription(SessionDescription.Type.ANSWER, sdp),
        )
    }

    private fun onRemoteCandidate(mid: String, mline: Int, candidate: String) {
        if (candidate.isEmpty()) return
        val pc = peerConnection ?: return
        val ice = IceCandidate(mid, mline, candidate)
        if (remoteDescriptionSet) pc.addIceCandidate(ice) else queuedRemoteCandidates.add(ice)
    }

    private fun flushQueuedCandidates(pc: PeerConnection) {
        synchronized(queuedRemoteCandidates) {
            queuedRemoteCandidates.forEach { pc.addIceCandidate(it) }
            queuedRemoteCandidates.clear()
        }
    }

    // ------------------------------------------------------------------ frame

    /** Sends one frame over the data channel. Returns false when the lane is closed. */
    fun sendFrame(data: ByteArray, binary: Boolean): Boolean {
        val channel = dataChannel ?: return false
        if (!channelOpen || channel.state() != DataChannel.State.OPEN) return false
        // DataChannel.Buffer is built on a ByteBuffer, not a raw array.
        return channel.send(DataChannel.Buffer(ByteBuffer.wrap(data), binary))
    }

    // --------------------------------------------------------------- observer

    private val localCandidateSender: (IceCandidate) -> Unit = { candidate ->
        sendSignaling(
            Packet.build(
                Packet.TYPE to "rtc_candidate",
                "mid" to (candidate.sdpMid ?: ""),
                "mline" to candidate.sdpMLineIndex,
                "candidate" to candidate.sdp,
            ),
        )
    }

    private val observer = object : PeerConnection.Observer {
        override fun onSignalingChange(state: PeerConnection.SignalingState?) = Unit

        override fun onIceConnectionChange(state: PeerConnection.IceConnectionState?) {
            Log.i(TAG, "ice connection: $state")
        }

        override fun onIceConnectionReceivingChange(receiving: Boolean) = Unit

        override fun onIceGatheringChange(state: PeerConnection.IceGatheringState?) = Unit

        override fun onIceCandidate(candidate: IceCandidate?) {
            candidate?.let(localCandidateSender)
        }

        override fun onIceCandidatesRemoved(candidates: Array<out IceCandidate>?) = Unit

        override fun onAddStream(stream: MediaStream?) = Unit

        override fun onRemoveStream(stream: MediaStream?) = Unit

        /** The Mac created the channel; adopt it and watch its state. */
        override fun onDataChannel(channel: DataChannel?) {
            if (channel?.label() != CHANNEL_LABEL) return
            dataChannel = channel
            channel.registerObserver(channelObserver)
        }

        override fun onRenegotiationNeeded() = Unit

        override fun onAddTrack(receiver: RtpReceiver?, streams: Array<out MediaStream>?) = Unit

        override fun onConnectionChange(newState: PeerConnection.PeerConnectionState?) {
            Log.i(TAG, "peer state: $newState")
            if (newState == PeerConnection.PeerConnectionState.FAILED ||
                newState == PeerConnection.PeerConnectionState.CLOSED
            ) {
                channelOpen = false
            }
        }
    }

    private val channelObserver = object : DataChannel.Observer {
        override fun onBufferedAmountChange(previousAmount: Long) = Unit

        override fun onStateChange() {
            val channel = dataChannel ?: return
            val open = channel.state() == DataChannel.State.OPEN
            channelOpen = open
            if (open) onLinkUp("P2P · STUN")
        }

        override fun onMessage(buffer: DataChannel.Buffer?) {
            if (buffer == null) return
            val bytes = ByteArray(buffer.data.remaining())
            buffer.data.get(bytes)
            onFrame(bytes, buffer.binary)
        }
    }

    /**
     * Minimal SdpObserver. org.webrtc.SdpObserver declares four callbacks —
     * onCreateSuccess, onCreateFailure, onSetSuccess and onSetFailure — and all four
     * must be implemented.
     */
    private open class SimpleSdpObserver : org.webrtc.SdpObserver {
        override fun onCreateSuccess(desc: SessionDescription?) = Unit
        override fun onCreateFailure(error: String?) = Unit
        override fun onSetSuccess() = Unit
        override fun onSetFailure(error: String?) = Unit
    }
}
