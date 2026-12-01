import CoreFoundation
import CoreMedia
import CoreMediaIO
import CoreVideo
import Darwin
import Foundation

@_silgen_name("shm_open")
private func c_shm_open(_ name: UnsafePointer<CChar>, _ oflag: Int32, _ mode: mode_t) -> Int32

/// Shared-memory frame header written by AndroidBridgeMac (WebcamReceiver) and read by
/// the AndroidBridgeCamera CoreMediaIO DAL plugin.
/// Layout matches `/androidbridge_camera` (8 MB POSIX shared memory).
private struct SharedCameraHeader {
    var magic: UInt32          // 0x4142434D ("ABCM")
    var sequence: UInt64       // monotonically incremented per frame
    var width: UInt32
    var height: UInt32
    var yBytesPerRow: UInt32
    var uvBytesPerRow: UInt32
    var yByteCount: UInt32
    var uvByteCount: UInt32
}

private let kSharedMemoryName = "/androidbridge_camera"
private let kSharedMemorySize = 8 * 1024 * 1024
private let kSharedMagic: UInt32 = 0x4142434D
private let kDefaultWidth: Int32 = 1280
private let kDefaultHeight: Int32 = 720
private let kDefaultFPS: Double = 30.0

/// Holds the DAL plugin state: object IDs, CMSimpleQueue, shared memory mapping,
/// and 30fps dispatch timer that pushes the latest shared-memory NV12 frame into CoreMediaIO.
final class AndroidBridgeDALState: @unchecked Sendable {
    static let shared = AndroidBridgeDALState()

    var pluginObjectID: CMIOObjectID = CMIOObjectID(kCMIOObjectUnknown)
    var deviceObjectID: CMIOObjectID = CMIOObjectID(kCMIOObjectUnknown)
    var streamObjectID: CMIOObjectID = CMIOObjectID(kCMIOObjectUnknown)

    var queue: CMSimpleQueue?
    var queueAlteredProc: CMIODeviceStreamQueueAlteredProc?
    var queueAlteredRefCon: UnsafeMutableRawPointer?

    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var shmPtr: UnsafeMutableRawPointer?
    private var shmFD: Int32 = -1
    private var lastSequence: UInt64 = 0
    private var lastPixelBuffer: CVPixelBuffer?
    private var formatDescription: CMVideoFormatDescription?
    private var frameCount: Int64 = 0
    private var streaming = false

    private init() {}

    func ensureSharedMemory() {
        guard shmPtr == nil else { return }
        let fd = c_shm_open(kSharedMemoryName, O_RDONLY, 0o666)
        guard fd >= 0 else { return }
        let ptr = mmap(nil, kSharedMemorySize, PROT_READ, MAP_SHARED, fd, 0)
        if ptr == MAP_FAILED {
            close(fd)
            return
        }
        shmFD = fd
        shmPtr = ptr
    }

    func createQueueIfNeeded() -> Unmanaged<CMSimpleQueue>? {
        lock.lock()
        defer { lock.unlock() }
        if queue == nil {
            var q: CMSimpleQueue?
            CMSimpleQueueCreate(allocator: kCFAllocatorDefault, capacity: 30, queueOut: &q)
            queue = q
        }
        guard let q = queue else { return nil }
        return Unmanaged.passRetained(q)
    }

    func startStream() {
        lock.lock()
        guard !streaming else {
            lock.unlock()
            return
        }
        streaming = true
        frameCount = 0
        lock.unlock()

        ensureSharedMemory()

        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        t.schedule(deadline: .now(), repeating: 1.0 / kDefaultFPS)
        t.setEventHandler { [weak self] in
            self?.produceFrame()
        }
        timer = t
        t.resume()
    }

    func stopStream() {
        lock.lock()
        streaming = false
        timer?.cancel()
        timer = nil
        lock.unlock()
    }

    private func produceFrame() {
        lock.lock()
        let isRunning = streaming
        let q = queue
        let alteredProc = queueAlteredProc
        let alteredRef = queueAlteredRefCon
        lock.unlock()

        guard isRunning, let q else { return }
        if CMSimpleQueueGetCount(q) >= CMSimpleQueueGetCapacity(q) { return }

        ensureSharedMemory()
        let pixelBuffer = readSharedPixelBuffer() ?? lastPixelBuffer ?? makeBlankNV12Buffer()
        guard let pb = pixelBuffer else { return }
        lastPixelBuffer = pb

        var fmtDesc = formatDescription
        let pbWidth = CVPixelBufferGetWidth(pb)
        let pbHeight = CVPixelBufferGetHeight(pb)
        if fmtDesc == nil ||
            CMVideoFormatDescriptionGetDimensions(fmtDesc!).width != Int32(pbWidth) ||
            CMVideoFormatDescriptionGetDimensions(fmtDesc!).height != Int32(pbHeight) {
            var newDesc: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pb,
                formatDescriptionOut: &newDesc
            )
            formatDescription = newDesc
            fmtDesc = newDesc
        }
        guard let desc = fmtDesc else { return }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(kDefaultFPS)),
            presentationTimeStamp: CMTime(value: frameCount, timescale: CMTimeScale(kDefaultFPS)),
            decodeTimeStamp: .invalid
        )
        frameCount += 1

        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sb = sampleBuffer else { return }

        let retained = Unmanaged.passRetained(sb).toOpaque()
        if CMSimpleQueueEnqueue(q, element: retained) == noErr {
            alteredProc?(streamObjectID, retained, alteredRef)
        } else {
            Unmanaged<CMSampleBuffer>.fromOpaque(retained).release()
        }
    }

    private func readSharedPixelBuffer() -> CVPixelBuffer? {
        guard let base = shmPtr else { return nil }
        let header = base.load(as: SharedCameraHeader.self)
        guard header.magic == kSharedMagic,
              header.width > 0, header.height > 0,
              header.yByteCount > 0, header.uvByteCount > 0 else {
            return nil
        }
        let headerSize = MemoryLayout<SharedCameraHeader>.stride
        let totalNeeded = headerSize + Int(header.yByteCount) + Int(header.uvByteCount)
        guard totalNeeded <= kSharedMemorySize else { return nil }
        if header.sequence == lastSequence, let cached = lastPixelBuffer {
            return cached
        }

        var pbOut: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(header.width),
            Int(header.height),
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pbOut
        )
        guard status == kCVReturnSuccess, let pb = pbOut else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        let ySrc = base.advanced(by: headerSize)
        let uvSrc = ySrc.advanced(by: Int(header.yByteCount))

        if let yDst = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let dstStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let srcStride = Int(header.yBytesPerRow)
            let rows = Int(header.height)
            let copyBytes = min(dstStride, srcStride)
            for r in 0..<rows {
                memcpy(yDst.advanced(by: r * dstStride), ySrc.advanced(by: r * srcStride), copyBytes)
            }
        }
        if let uvDst = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let dstStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let srcStride = Int(header.uvBytesPerRow)
            let rows = Int(header.height) / 2
            let copyBytes = min(dstStride, srcStride)
            for r in 0..<rows {
                memcpy(uvDst.advanced(by: r * dstStride), uvSrc.advanced(by: r * srcStride), copyBytes)
            }
        }

        lastSequence = header.sequence
        return pb
    }

    private func makeBlankNV12Buffer() -> CVPixelBuffer? {
        var pbOut: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(kDefaultWidth),
            Int(kDefaultHeight),
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &pbOut
        )
        guard status == kCVReturnSuccess, let pb = pbOut else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            memset(yBase, 16, CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * Int(kDefaultHeight))
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            memset(uvBase, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * Int(kDefaultHeight / 2))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    func makeDefaultFormatDescription() -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            width: kDefaultWidth,
            height: kDefaultHeight,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        return desc
    }
}

// MARK: - CoreMediaIO DAL C-Interface Implementation

private struct PlugInRefBox {
    var interfacePtr: UnsafeMutablePointer<CMIOHardwarePlugInInterface>
    var refCount: UInt32
}

private func dalQueryInterface(
    _ selfPtr: UnsafeMutableRawPointer?,
    _ iid: REFIID,
    _ ppv: UnsafeMutablePointer<LPVOID?>?
) -> HRESULT {
    guard let selfPtr, let ppv else { return HRESULT(bitPattern: 0x80000005) }
    let box = selfPtr.assumingMemoryBound(to: PlugInRefBox.self)
    box.pointee.refCount += 1
    ppv.pointee = selfPtr
    return S_OK
}

private func dalAddRef(_ selfPtr: UnsafeMutableRawPointer?) -> ULONG {
    guard let selfPtr else { return 0 }
    let box = selfPtr.assumingMemoryBound(to: PlugInRefBox.self)
    box.pointee.refCount += 1
    return box.pointee.refCount
}

private func dalRelease(_ selfPtr: UnsafeMutableRawPointer?) -> ULONG {
    guard let selfPtr else { return 0 }
    let box = selfPtr.assumingMemoryBound(to: PlugInRefBox.self)
    if box.pointee.refCount > 0 { box.pointee.refCount -= 1 }
    return box.pointee.refCount
}

private func dalInitialize(_ selfPtr: CMIOHardwarePlugInRef?) -> OSStatus {
    noErr
}

private func dalInitializeWithObjectID(
    _ selfPtr: CMIOHardwarePlugInRef?,
    _ objectID: CMIOObjectID
) -> OSStatus {
    let state = AndroidBridgeDALState.shared
    state.pluginObjectID = objectID

    var devID = CMIOObjectID(kCMIOObjectUnknown)
    CMIOObjectCreate(selfPtr, CMIOObjectID(kCMIOObjectSystemObject), CMIOClassID(kCMIODeviceClassID), &devID)
    state.deviceObjectID = devID

    var streamID = CMIOObjectID(kCMIOObjectUnknown)
    CMIOObjectCreate(selfPtr, devID, CMIOClassID(kCMIOStreamClassID), &streamID)
    state.streamObjectID = streamID

    var devices = [devID]
    CMIOObjectsPublishedAndDied(selfPtr, CMIOObjectID(kCMIOObjectSystemObject), 1, &devices, 0, nil)
    var streams = [streamID]
    CMIOObjectsPublishedAndDied(selfPtr, devID, 1, &streams, 0, nil)
    return noErr
}

private func dalTeardown(_ selfPtr: CMIOHardwarePlugInRef?) -> OSStatus {
    AndroidBridgeDALState.shared.stopStream()
    return noErr
}

private func dalObjectShow(_ selfPtr: CMIOHardwarePlugInRef?, _ objectID: CMIOObjectID) {
    NSLog("AndroidBridgeCamera DAL object: \(objectID)")
}

private func dalObjectHasProperty(
    _ selfPtr: CMIOHardwarePlugInRef?,
    _ objectID: CMIOObjectID,
    _ address: UnsafePointer<CMIOObjectPropertyAddress>?
) -> DarwinBoolean {
    guard let addr = address?.pointee else { return false }
    let state = AndroidBridgeDALState.shared

    if objectID == state.deviceObjectID {
        switch addr.mSelector {
        case CMIOObjectPropertySelector(kCMIOObjectPropertyName),
             CMIOObjectPropertySelector(kCMIOObjectPropertyManufacturer),
             CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID),
             CMIOObjectPropertySelector(kCMIODevicePropertyModelUID),
             CMIOObjectPropertySelector(kCMIODevicePropertyTransportType),
             CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsAlive),
             CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunning),
             CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
             CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
             CMIOObjectPropertySelector(kCMIODevicePropertyDeviceCanBeDefaultDevice):
            return true
        default:
            return false
        }
    }

    if objectID == state.streamObjectID {
        switch addr.mSelector {
        case CMIOObjectPropertySelector(kCMIOObjectPropertyName),
             CMIOObjectPropertySelector(kCMIOStreamPropertyDirection),
             CMIOObjectPropertySelector(kCMIOStreamPropertyFormatDescription),
             CMIOObjectPropertySelector(kCMIOStreamPropertyFormatDescriptions),
             CMIOObjectPropertySelector(kCMIOStreamPropertyFrameRate),
             CMIOObjectPropertySelector(kCMIOStreamPropertyFrameRates),
             CMIOObjectPropertySelector(kCMIOStreamPropertyFrameRateRanges):
            return true
        default:
            return false
        }
    }
    return false
}

private func dalObjectIsPropertySettable(
    _ selfPtr: CMIOHardwarePlugInRef?,
    _ objectID: CMIOObjectID,
    _ address: UnsafePointer<CMIOObjectPropertyAddress>?,
    _ isSettable: UnsafeMutablePointer<DarwinBoolean>?
) -> OSStatus {
    isSettable?.pointee = false
    return noErr
}

private func dalObjectGetPropertyDataSize(
    _ selfPtr: CMIOHardwarePlugInRef?,
    _ objectID: CMIOObjectID,
    _ address: UnsafePointer<CMIOObjectPropertyAddress>?,
    _ qualifierDataSize: UInt32,
    _ qualifierData: UnsafeRawPointer?,
    _ dataSize: UnsafeMutablePointer<UInt32>?
) -> OSStatus {
    guard let addr = address?.pointee, let dataSize else { return OSStatus(kCMIOHardwareBadPropertySizeError) }
    switch addr.mSelector {
    case CMIOObjectPropertySelector(kCMIOObjectPropertyName),
         CMIOObjectPropertySelector(kCMIOObjectPropertyManufacturer),
         CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID),
         CMIOObjectPropertySelector(kCMIODevicePropertyModelUID),
         CMIOObjectPropertySelector(kCMIOStreamPropertyFormatDescription),
         CMIOObjectPropertySelector(kCMIOStreamPropertyFormatDescriptions):
        dataSize.pointee = UInt32(MemoryLayout<CFTypeRef>.size)
    case CMIOObjectPropertySelector(kCMIODevicePropertyStreams):
        dataSize.pointee = UInt32(MemoryLayout<CMIOStreamID>.size)
    case CMIOObjectPropertySelector(kCMIOStreamPropertyFrameRate),
         CMIOObjectPropertySelector(kCMIOStreamPropertyFrameRates):
        dataSize.pointee = UInt32(MemoryLayout<Float64>.size)
    case CMIOObjectPropertySelector(kCMIOStreamPropertyFrameRateRanges):
        dataSize.pointee = UInt32(MemoryLayout<AudioValueRange>.size)
    default:
        dataSize.pointee = UInt32(MemoryLayout<UInt32>.size)
    }
    return noErr
}

private func writeCF(_ obj: AnyObject, to data: UnsafeMutableRawPointer, used: UnsafeMutablePointer<UInt32>) {
    let retained = Unmanaged.passRetained(obj).toOpaque()
    data.assumingMemoryBound(to: UnsafeRawPointer.self).pointee = UnsafeRawPointer(retained)
    used.pointee = UInt32(MemoryLayout<CFTypeRef>.size)
}

private func dalObjectGetPropertyData(
    _ selfPtr: CMIOHardwarePlugInRef?,
    _ objectID: CMIOObjectID,
    _ address: UnsafePointer<CMIOObjectPropertyAddress>?,
    _ qualifierDataSize: UInt32,
    _ qualifierData: UnsafeRawPointer?,
    _ dataSize: UInt32,
    _ dataUsed: UnsafeMutablePointer<UInt32>?,
    _ data: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let addr = address?.pointee, let data, let dataUsed else {
        return OSStatus(kCMIOHardwareBadPropertySizeError)
    }
    let state = AndroidBridgeDALState.shared

    switch addr.mSelector {
    case CMIOObjectPropertySelector(kCMIOObjectPropertyName):
        writeCF("AndroidBridge Camera" as CFString, to: data, used: dataUsed)
    case CMIOObjectPropertySelector(kCMIOObjectPropertyManufacturer):
        writeCF("AndroidBridge" as CFString, to: data, used: dataUsed)
    case CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID):
        writeCF("com.androidbridge.camera.device" as CFString, to: data, used: dataUsed)
    case CMIOObjectPropertySelector(kCMIODevicePropertyModelUID):
        writeCF("AndroidBridge Virtual Camera" as CFString, to: data, used: dataUsed)
    case CMIOObjectPropertySelector(kCMIODevicePropertyTransportType):
        data.assumingMemoryBound(to: UInt32.self).pointee = UInt32(0x76697274)
        dataUsed.pointee = UInt32(MemoryLayout<UInt32>.size)
    case CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsAlive),
         CMIOObjectPropertySelector(kCMIODevicePropertyDeviceCanBeDefaultDevice):
        data.assumingMemoryBound(to: UInt32.self).pointee = 1
        dataUsed.pointee = UInt32(MemoryLayout<UInt32>.size)
    case CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunning),
         CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere):
        data.assumingMemoryBound(to: UInt32.self).pointee = 0
        dataUsed.pointee = UInt32(MemoryLayout<UInt32>.size)
    case CMIOObjectPropertySelector(kCMIODevicePropertyStreams):
        data.assumingMemoryBound(to: CMIOStreamID.self).pointee = state.streamObjectID
        dataUsed.pointee = UInt32(MemoryLayout<CMIOStreamID>.size)
    case CMIOObjectPropertySelector(kCMIOStreamPropertyDirection):
        data.assumingMemoryBound(to: UInt32.self).pointee = 1 // source/capture stream
        dataUsed.pointee = UInt32(MemoryLayout<UInt32>.size)
    case CMIOObjectPropertySelector(kCMIOStreamPropertyFormatDescription):
        if let desc = state.makeDefaultFormatDescription() {
            writeCF(desc, to: data, used: dataUsed)
        }
    case CMIOObjectPropertySelector(kCMIOStreamPropertyFormatDescriptions):
        if let desc = state.makeDefaultFormatDescription() {
            let arr = [desc] as CFArray
            writeCF(arr, to: data, used: dataUsed)
        }
    case CMIOObjectPropertySelector(kCMIOStreamPropertyFrameRate),
         CMIOObjectPropertySelector(kCMIOStreamPropertyFrameRates):
        data.assumingMemoryBound(to: Float64.self).pointee = kDefaultFPS
        dataUsed.pointee = UInt32(MemoryLayout<Float64>.size)
    case CMIOObjectPropertySelector(kCMIOStreamPropertyFrameRateRanges):
        data.assumingMemoryBound(to: AudioValueRange.self).pointee = AudioValueRange(mMinimum: 15, mMaximum: 30)
        dataUsed.pointee = UInt32(MemoryLayout<AudioValueRange>.size)
    default:
        return OSStatus(kCMIOHardwareUnknownPropertyError)
    }
    return noErr
}

private func dalObjectSetPropertyData(
    _ selfPtr: CMIOHardwarePlugInRef?,
    _ objectID: CMIOObjectID,
    _ address: UnsafePointer<CMIOObjectPropertyAddress>?,
    _ qualifierDataSize: UInt32,
    _ qualifierData: UnsafeRawPointer?,
    _ dataSize: UInt32,
    _ data: UnsafeRawPointer?
) -> OSStatus {
    noErr
}

private func dalDeviceSuspend(_ selfPtr: CMIOHardwarePlugInRef?, _ device: CMIODeviceID) -> OSStatus {
    AndroidBridgeDALState.shared.stopStream()
    return noErr
}

private func dalDeviceResume(_ selfPtr: CMIOHardwarePlugInRef?, _ device: CMIODeviceID) -> OSStatus {
    AndroidBridgeDALState.shared.startStream()
    return noErr
}

private func dalDeviceStartStream(
    _ selfPtr: CMIOHardwarePlugInRef?,
    _ device: CMIODeviceID,
    _ stream: CMIOStreamID
) -> OSStatus {
    AndroidBridgeDALState.shared.startStream()
    return noErr
}

private func dalDeviceStopStream(
    _ selfPtr: CMIOHardwarePlugInRef?,
    _ device: CMIODeviceID,
    _ stream: CMIOStreamID
) -> OSStatus {
    AndroidBridgeDALState.shared.stopStream()
    return noErr
}

private func dalDeviceProcessAVCCommand(
    _ selfPtr: CMIOHardwarePlugInRef?,
    _ device: CMIODeviceID,
    _ ioAVCCommand: UnsafeMutablePointer<CMIODeviceAVCCommand>?
) -> OSStatus {
    OSStatus(kCMIOHardwareUnsupportedOperationError)
}

private func dalDeviceProcessRS422Command(
    _ selfPtr: CMIOHardwarePlugInRef?,
    _ device: CMIODeviceID,
    _ ioRS422Command: UnsafeMutablePointer<CMIODeviceRS422Command>?
) -> OSStatus {
    OSStatus(kCMIOHardwareUnsupportedOperationError)
}

private func dalStreamCopyBufferQueue(
    _ selfPtr: CMIOHardwarePlugInRef?,
    _ stream: CMIOStreamID,
    _ queueAlteredProc: CMIODeviceStreamQueueAlteredProc?,
    _ queueAlteredRefCon: UnsafeMutableRawPointer?,
    _ queueOut: UnsafeMutablePointer<Unmanaged<CMSimpleQueue>?>?
) -> OSStatus {
    let state = AndroidBridgeDALState.shared
    state.queueAlteredProc = queueAlteredProc
    state.queueAlteredRefCon = queueAlteredRefCon
    queueOut?.pointee = state.createQueueIfNeeded()
    return noErr
}

private func dalStreamDeckPlay(_ selfPtr: CMIOHardwarePlugInRef?, _ stream: CMIOStreamID) -> OSStatus {
    OSStatus(kCMIOHardwareUnsupportedOperationError)
}

private func dalStreamDeckStop(_ selfPtr: CMIOHardwarePlugInRef?, _ stream: CMIOStreamID) -> OSStatus {
    OSStatus(kCMIOHardwareUnsupportedOperationError)
}

private func dalStreamDeckJog(_ selfPtr: CMIOHardwarePlugInRef?, _ stream: CMIOStreamID, _ speed: Int32) -> OSStatus {
    OSStatus(kCMIOHardwareUnsupportedOperationError)
}

private func dalStreamDeckCueTo(
    _ selfPtr: CMIOHardwarePlugInRef?,
    _ stream: CMIOStreamID,
    _ frameNumber: Float64,
    _ playOnCue: DarwinBoolean
) -> OSStatus {
    OSStatus(kCMIOHardwareUnsupportedOperationError)
}

/// CoreMediaIO DAL plugin C entry point declared in Info.plist `CFPlugInFactories`.
@_cdecl("AndroidBridgeCameraPlugInMain")
public func AndroidBridgeCameraPlugInMain(
    _ allocator: CFAllocator?,
    _ requestedTypeUUID: CFUUID?
) -> UnsafeMutableRawPointer? {
    let iface = UnsafeMutablePointer<CMIOHardwarePlugInInterface>.allocate(capacity: 1)
    iface.initialize(to: CMIOHardwarePlugInInterface(
        _reserved: nil,
        QueryInterface: dalQueryInterface,
        AddRef: dalAddRef,
        Release: dalRelease,
        Initialize: dalInitialize,
        InitializeWithObjectID: dalInitializeWithObjectID,
        Teardown: dalTeardown,
        ObjectShow: dalObjectShow,
        ObjectHasProperty: dalObjectHasProperty,
        ObjectIsPropertySettable: dalObjectIsPropertySettable,
        ObjectGetPropertyDataSize: dalObjectGetPropertyDataSize,
        ObjectGetPropertyData: dalObjectGetPropertyData,
        ObjectSetPropertyData: dalObjectSetPropertyData,
        DeviceSuspend: dalDeviceSuspend,
        DeviceResume: dalDeviceResume,
        DeviceStartStream: dalDeviceStartStream,
        DeviceStopStream: dalDeviceStopStream,
        DeviceProcessAVCCommand: dalDeviceProcessAVCCommand,
        DeviceProcessRS422Command: dalDeviceProcessRS422Command,
        StreamCopyBufferQueue: dalStreamCopyBufferQueue,
        StreamDeckPlay: dalStreamDeckPlay,
        StreamDeckStop: dalStreamDeckStop,
        StreamDeckJog: dalStreamDeckJog,
        StreamDeckCueTo: dalStreamDeckCueTo
    ))
    let box = UnsafeMutablePointer<PlugInRefBox>.allocate(capacity: 1)
    box.initialize(to: PlugInRefBox(interfacePtr: iface, refCount: 1))
    return UnsafeMutableRawPointer(box)
}
