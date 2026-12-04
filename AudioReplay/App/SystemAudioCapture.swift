import AVFoundation
import CoreAudio

/// Values captured by real-time callbacks. Plain pointers only: no reference counting,
/// allocation or locking happens on the audio thread.
struct RealtimeContext: @unchecked Sendable {
    let ring: OpaquePointer
    let planes: UnsafeMutablePointer<UnsafePointer<Float>?>
    let outChannels: UInt32
    let sampleRate: Double

    static let maxPlanes = 16
}

/// Captures the mix of every process' audio output with a Core Audio process tap
/// read through a private aggregate device. No virtual driver is involved.
final class SystemAudioCapture: @unchecked Sendable {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var ring: AudioRingBuffer?
    private let planes = UnsafeMutablePointer<UnsafePointer<Float>?>.allocate(capacity: RealtimeContext.maxPlanes)
    private var formatListener: PropertyListener?
    private(set) var isRunning = false

    deinit {
        planes.deallocate()
    }

    /// Creates the tap and aggregate and starts IO. Must be called on the control queue.
    /// - Parameter onFormatChange: invoked (on `listenerQueue`) when the tap format changes.
    func start(pipeline: SourcePipeline, listenerQueue: DispatchQueue,
               onFormatChange: @escaping @Sendable () -> Void) throws {
        stop(pipeline: pipeline)

        // 1. Global stereo tap of every process except ourselves.
        let excluded = AudioDevices.currentProcessObject().map { [$0] } ?? []
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        let tapUUID = UUID()
        description.uuid = tapUUID
        description.name = "rehear System Tap"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr, tap != kAudioObjectUnknown else {
            throw CoreAudioError.status(status, "Falha ao criar Process Tap")
        }
        tapID = tap

        do {
            // 2. Private aggregate clocked by the current output device, containing the tap.
            let outputDevice = try AudioDevices.defaultOutputDevice()
            guard let outputUID = AudioDevices.uid(of: outputDevice) else {
                throw CoreAudioError.noDevice("Dispositivo de saída sem UID")
            }
            let aggregateUID = AudioDevices.aggregateUIDPrefix + UUID().uuidString
            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey: "rehear Aggregate",
                kAudioAggregateDeviceUIDKey: aggregateUID,
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]],
            ]
            var aggregate = AudioObjectID(kAudioObjectUnknown)
            status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate)
            guard status == noErr, aggregate != kAudioObjectUnknown else {
                throw CoreAudioError.status(status, "Falha ao criar dispositivo agregado")
            }
            aggregateID = aggregate

            // 3. Tap stream format (follows the output device's sample rate).
            var format: AudioStreamBasicDescription = try AudioDevices.get(tap, kAudioTapPropertyFormat,
                                                                          default: AudioStreamBasicDescription())
            if format.mSampleRate <= 0 { format.mSampleRate = AudioConstants.sampleRate }
            guard format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32 else {
                throw CoreAudioError.noDevice("Formato do tap não suportado")
            }

            guard let ring = pipeline.beginRun(sampleRate: format.mSampleRate) else {
                throw CoreAudioError.noDevice("Falha ao iniciar o pipeline do sistema")
            }
            self.ring = ring
            let context = RealtimeContext(ring: ring.raw, planes: planes, outChannels: 2, sampleRate: format.mSampleRate)

            // 4. Real-time IO block: only copies samples into the lock-free ring.
            var proc: AudioDeviceIOProcID?
            status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, inputData, inputTime, _, _ in
                SystemAudioCapture.handleInput(inputData, inputTime, context)
            }
            guard status == noErr, let proc else {
                throw CoreAudioError.status(status, "Falha ao criar IOProc")
            }
            procID = proc

            Self.requestLargeIOBuffer(on: aggregate)

            formatListener = PropertyListener(object: tap, selector: kAudioTapPropertyFormat,
                                              queue: listenerQueue, handler: onFormatChange)

            // Starting IO on a tap triggers the system audio recording permission prompt.
            status = AudioDeviceStart(aggregate, proc)
            guard status == noErr else {
                throw CoreAudioError.status(status, "Falha ao iniciar captura do sistema")
            }
            isRunning = true
            Log.capture.info("system capture started at \(format.mSampleRate) Hz")
        } catch {
            stop(pipeline: pipeline)
            throw error
        }
    }

    func stop(pipeline: SourcePipeline) {
        formatListener?.remove()
        formatListener = nil
        if aggregateID != kAudioObjectUnknown, let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        if ring != nil {
            pipeline.endRun()
            ring = nil
        }
        isRunning = false
    }

    /// Asks for ~43 ms IO buffers on our private aggregate. The HAL buffer size is a
    /// per-client setting, so this only reduces how often *our* IO thread wakes up
    /// (lower CPU/energy) without affecting other apps' latency. Best effort.
    private static func requestLargeIOBuffer(on device: AudioObjectID) {
        var range = AudioValueRange()
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        var addr = AudioDevices.address(kAudioDevicePropertyBufferFrameSizeRange)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &range) == noErr else { return }
        var frames = UInt32(min(max(2048, range.mMinimum), range.mMaximum))
        addr = AudioDevices.address(kAudioDevicePropertyBufferFrameSize)
        let status = AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
        if status != noErr {
            Log.capture.info("could not set IO buffer size (\(status))")
        }
    }

    /// Runs on the HAL real-time thread.
    private static func handleInput(_ inputData: UnsafePointer<AudioBufferList>,
                                    _ inputTime: UnsafePointer<AudioTimeStamp>,
                                    _ context: RealtimeContext) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        let count = list.count
        guard count > 0 else { return }

        // The tap's stream is the last one of the aggregate (sub-device inputs, if any, come first).
        let last = list[count - 1]
        var planeCount: UInt32
        var stride: UInt32
        var frames: UInt32
        if last.mNumberChannels >= 2 {
            guard let base = last.mData?.assumingMemoryBound(to: Float.self) else { return }
            let channels = last.mNumberChannels
            context.planes[0] = UnsafePointer(base)
            context.planes[1] = UnsafePointer(base + 1)
            planeCount = 2
            stride = channels
            frames = last.mDataByteSize / (4 * channels)
        } else if count >= 2, list[count - 2].mNumberChannels == 1 {
            let left = list[count - 2]
            context.planes[0] = left.mData.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)) }
            context.planes[1] = last.mData.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)) }
            planeCount = 2
            stride = 1
            frames = min(left.mDataByteSize, last.mDataByteSize) / 4
        } else {
            context.planes[0] = last.mData.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)) }
            planeCount = 1
            stride = 1
            frames = last.mDataByteSize / 4
        }
        guard frames > 0 else { return }

        let time = inputTime.pointee
        var flags: UInt32 = 0
        var host = time.mHostTime
        if time.mFlags.contains(.hostTimeValid) == false || host == 0 {
            host = mach_absolute_time()
            flags |= UInt32(ARRecordFlagHostTimeEstimated)
        }
        _ = ar_ring_write(context.ring, host, context.sampleRate, frames,
                          context.planes, planeCount, stride, context.outChannels, flags)
    }
}
