import AppKit
import AudioToolbox
import CoreAudio
import Foundation

/// Cooperates with multipoint Bluetooth headsets (e.g., Galaxy Buds) during phone calls:
/// ducks Mac default output from Bluetooth to Built-in Speakers while a phone call is `.active`,
/// and restores it once A2DP returns after `.idle` (polling up to 8s via `kAudioDevicePropertyDeviceIsAlive`).
/// Never fights a user's manual output device selection (backs off for 30s on manual changes).
@MainActor
final class AudioHandoffCoordinator {
    static let shared = AudioHandoffCoordinator()

    private var duckedBluetoothDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var expectedCurrentDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var isPerformingInternalSwitch = false
    private var manualOverrideCooldownUntil: Date = .distantPast
    private var restoreTask: Task<Void, Never>?
    private var sleepObserver: NSObjectProtocol?
    private var listenerInstalled = false

    private let outputDeviceChangedBlock: AudioObjectPropertyListenerBlock = { _, _ in
        Task { @MainActor in
            AudioHandoffCoordinator.shared.handleSystemDefaultOutputChanged()
        }
    }

    private init() {}

    func activate() {
        guard !listenerInstalled else { return }
        listenerInstalled = true

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.main,
            outputDeviceChangedBlock
        )
        if status != noErr {
            NSLog("AndroidBridge/AudioHandoff: failed to install default-output listener osstatus=\(status)")
        }

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                AudioHandoffCoordinator.shared.restoreImmediately()
            }
        }
    }

    func onCallPhaseChanged(_ phase: CallState.Phase, isRelayAudio: Bool) {
        switch phase {
        case .active:
            restoreTask?.cancel()
            restoreTask = nil
            guard !isRelayAudio else { return }
            guard BridgeSettingsStore.shared.callAudioFallback == "builtin" else { return }
            guard Date() >= manualOverrideCooldownUntil else {
                NSLog("AndroidBridge/AudioHandoff: respecting 30s manual device cooldown; skipping duck")
                return
            }
            guard duckedBluetoothDeviceID == AudioDeviceID(kAudioObjectUnknown) else { return }

            let currentID = Self.defaultOutputDeviceID()
            guard currentID != AudioDeviceID(kAudioObjectUnknown),
                  Self.isBluetoothOutputDevice(currentID),
                  let builtInID = Self.builtInOutputDeviceID(),
                  builtInID != currentID else {
                return
            }
            duckedBluetoothDeviceID = currentID
            if setDefaultOutputDevice(builtInID) {
                NSLog("AndroidBridge/AudioHandoff: ducked Mac output BT id=\(currentID) -> Built-in id=\(builtInID)")
            } else {
                duckedBluetoothDeviceID = AudioDeviceID(kAudioObjectUnknown)
            }

        case .idle:
            scheduleRestoreDuckedDevice()

        case .dialing, .ringing, .held:
            break
        }
    }

    func restoreImmediately() {
        restoreTask?.cancel()
        restoreTask = nil
        let targetID = duckedBluetoothDeviceID
        guard targetID != AudioDeviceID(kAudioObjectUnknown) else { return }
        duckedBluetoothDeviceID = AudioDeviceID(kAudioObjectUnknown)
        expectedCurrentDeviceID = AudioDeviceID(kAudioObjectUnknown)
        guard Date() >= manualOverrideCooldownUntil else { return }
        if Self.isDeviceAliveAndPresent(targetID) {
            _ = setDefaultOutputDevice(targetID)
            NSLog("AndroidBridge/AudioHandoff: restored output BT id=\(targetID) immediately")
        }
    }

    private func scheduleRestoreDuckedDevice() {
        restoreTask?.cancel()
        let targetID = duckedBluetoothDeviceID
        guard targetID != AudioDeviceID(kAudioObjectUnknown) else { return }

        restoreTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = Date().addingTimeInterval(8.0)
            while Date() < deadline {
                if Task.isCancelled { return }
                guard Date() >= self.manualOverrideCooldownUntil else {
                    self.duckedBluetoothDeviceID = AudioDeviceID(kAudioObjectUnknown)
                    return
                }
                if Self.isDeviceAliveAndPresent(targetID) {
                    let ok = self.setDefaultOutputDevice(targetID)
                    NSLog("AndroidBridge/AudioHandoff: restored BT output id=\(targetID) ok=\(ok)")
                    self.duckedBluetoothDeviceID = AudioDeviceID(kAudioObjectUnknown)
                    self.expectedCurrentDeviceID = AudioDeviceID(kAudioObjectUnknown)
                    return
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            NSLog("AndroidBridge/AudioHandoff: BT output id=\(targetID) did not return within 8s; leaving current output")
            self.duckedBluetoothDeviceID = AudioDeviceID(kAudioObjectUnknown)
            self.expectedCurrentDeviceID = AudioDeviceID(kAudioObjectUnknown)
        }
    }

    private func handleSystemDefaultOutputChanged() {
        guard !isPerformingInternalSwitch else { return }
        let current = Self.defaultOutputDeviceID()
        if expectedCurrentDeviceID != AudioDeviceID(kAudioObjectUnknown), current != expectedCurrentDeviceID {
            manualOverrideCooldownUntil = Date().addingTimeInterval(30.0)
            duckedBluetoothDeviceID = AudioDeviceID(kAudioObjectUnknown)
            expectedCurrentDeviceID = AudioDeviceID(kAudioObjectUnknown)
            restoreTask?.cancel()
            restoreTask = nil
            NSLog("AndroidBridge/AudioHandoff: detected manual output change -> 30s backoff")
        }
    }

    @discardableResult
    private func setDefaultOutputDevice(_ deviceID: AudioDeviceID) -> Bool {
        var dev = deviceID
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        isPerformingInternalSwitch = true
        expectedCurrentDeviceID = deviceID
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &dev
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.isPerformingInternalSwitch = false
        }
        return status == noErr
    }

    // MARK: - CoreAudio Queries

    private static func defaultOutputDeviceID() -> AudioDeviceID {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr else {
            return AudioDeviceID(kAudioObjectUnknown)
        }
        return deviceID
    }

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &ids) == noErr else {
            return []
        }
        return ids
    }

    private static func hasOutputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr else { return false }
        return size > 0
    }

    private static func transportType(_ deviceID: AudioDeviceID) -> UInt32 {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return 0
        }
        return transport
    }

    private static func isBluetoothOutputDevice(_ deviceID: AudioDeviceID) -> Bool {
        let t = transportType(deviceID)
        return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func builtInOutputDeviceID() -> AudioDeviceID? {
        for id in allDeviceIDs() where hasOutputStreams(id) {
            if transportType(id) == kAudioDeviceTransportTypeBuiltIn {
                return id
            }
        }
        return nil
    }

    private static func isDeviceAliveAndPresent(_ deviceID: AudioDeviceID) -> Bool {
        guard allDeviceIDs().contains(deviceID), hasOutputStreams(deviceID) else { return false }
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &alive) == noErr else { return false }
        return alive == 1
    }
}
