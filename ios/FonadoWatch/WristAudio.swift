import AVFoundation
import os

/// CallKit owns the audio session. The transport exchanges 60 ms of mono PCM at 16 kHz.
final class WristAudio: @unchecked Sendable {
    private static let frames = 960
    private static let rate = 16_000.0
    private let control = NSLock()
    private var stream: Stream?
    private var muted = false
    private var nextSilentPacket: UInt64 = 0

    init() {}

    func start() throws {
        try control.withLock {
            if stream?.engine.isRunning == true { return }
            stream?.engine.stop()
            stream = nil
            let next = try Stream(muted: muted)
            try next.engine.start()
            stream = next
            nextSilentPacket = 0
        }
    }

    func stop() {
        control.withLock {
            stream?.engine.stop()
            stream = nil // New callbacks and buffers for each call.
        }
    }

    func setMuted(_ muted: Bool) {
        control.withLock {
            guard self.muted != muted else { return }
            self.muted = muted
            nextSilentPacket = 0
            stream?.setMuted(muted)
        }
    }

    func readMicrophone() -> [Int16]? {
        control.withLock {
            guard let stream, stream.engine.isRunning else { return nil }
            guard muted else { return stream.packet() }
            // Keep the return path alive even if hardware mute stops capture callbacks.
            let now = DispatchTime.now().uptimeNanoseconds
            guard now >= nextSilentPacket else { return nil }
            // Anchor deadlines to the packet clock, not the jitter in the UI timer.
            nextSilentPacket += 60_000_000
            if nextSilentPacket <= now { nextSilentPacket = now + 60_000_000 }
            return Array(repeating: 0, count: Self.frames)
        }
    }

    func play(_ samples: [Int16]) {
        guard samples.count == Self.frames else { return }
        control.withLock {
            guard let stream, stream.engine.isRunning else { return }
            let floats = samples.map { Float(Int16(littleEndian: $0)) / 32768 }
            floats.withUnsafeBufferPointer { block in
                stream.playback.withLockUnchecked { $0.write(block.baseAddress!, block.count) }
            }
        }
    }

    private enum AudioError: LocalizedError {
        case noRoute
        var errorDescription: String? { "Mikrofon oder Lautsprecher der Watch ist nicht verfügbar." }
    }

    /// The render callbacks share only preallocated rings. They never wait for the UI,
    /// convert sample rates, allocate packets or interact with the phone.
    private final class Stream {
        let engine = AVAudioEngine()
        let playback = OSAllocatedUnfairLock(initialState: Ring(capacity: 3 * frames))
        let capture: OSAllocatedUnfairLock<Ring>
        let converter: AVAudioConverter
        let input: AVAudioPCMBuffer
        let output: AVAudioPCMBuffer
        var pending: [Int16] = []

        init(muted: Bool) throws {
            let mic = engine.inputNode
            let inputRoute = mic.inputFormat(forBus: 0)
            let outputRoute = engine.outputNode.outputFormat(forBus: 0)
            guard inputRoute.sampleRate > 0, inputRoute.channelCount > 0,
                  outputRoute.sampleRate > 0, outputRoute.channelCount > 0 else {
                throw AudioError.noRoute
            }
            // Enabling voice processing on either node enables echo cancellation for both.
            try mic.setVoiceProcessingEnabled(true)
            let hardware = mic.outputFormat(forBus: 0)
            let rateIn = hardware.sampleRate
            guard hardware.channelCount > 0, rateIn >= 8_000, rateIn <= 192_000,
                  hardware.commonFormat == .pcmFormatFloat32, !hardware.isInterleaved,
                  engine.outputNode.inputFormat(forBus: 0).channelCount > 0,
                  let mono = AVAudioFormat(standardFormatWithSampleRate: rateIn, channels: 1),
                  let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate,
                                          channels: 1, interleaved: false),
                  let speaker = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                  let conversion = AVAudioConverter(from: mono, to: pcm),
                  let sourceBuffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(ceil(rateIn * 0.06))),
                  let packetBuffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(frames))
            else { throw AudioError.noRoute }

            converter = conversion
            converter.primeMethod = .none
            input = sourceBuffer
            output = packetBuffer
            capture = OSAllocatedUnfairLock(initialState: Ring(capacity: 2 * Int(input.frameCapacity)))
            pending.reserveCapacity(2 * frames)
            setMuted(muted)

            // Use the processed first channel. A sink receives device-sized buffers instead
            // of the longer, variable batches delivered by a recording tap.
            let sink = AVAudioSinkNode { [capture] _, length, list in
                let buffer = list.pointee.mBuffers
                guard buffer.mNumberChannels == 1, buffer.mDataByteSize >= length * 4,
                      let source = buffer.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
                _ = capture.withLockIfAvailableUnchecked { $0.write(source, Int(length)) }
                return noErr
            }
            let source = AVAudioSourceNode(format: speaker) { [playback] silent, _, length, list in
                let buffer = list.pointee.mBuffers
                guard buffer.mNumberChannels == 1, buffer.mDataByteSize >= length * 4,
                      let destination = buffer.mData?.assumingMemoryBound(to: Float.self) else { return kAudio_ParamError }
                let requested = Int(length)
                let n = playback.withLockIfAvailableUnchecked { $0.read(destination, requested) } ?? 0
                if n < requested { destination.advanced(by: n).update(repeating: 0, count: requested - n) }
                silent.pointee = ObjCBool(n == 0)
                return noErr
            }
            engine.attach(sink)
            engine.attach(source)
            if #available(watchOS 27, *) {
                try engine.connectNode(mic, to: sink, format: hardware)
                try engine.connectNode(source, to: engine.mainMixerNode, format: speaker)
            } else {
                engine.connect(mic, to: sink, format: hardware)
                engine.connect(source, to: engine.mainMixerNode, format: speaker)
            }
            engine.prepare()
        }

        func setMuted(_ muted: Bool) {
            engine.inputNode.isVoiceProcessingInputMuted = muted
            // Neither partially converted nor buffered samples may cross a mute boundary.
            capture.withLock { $0.clear() }
            converter.reset()
            pending.removeAll(keepingCapacity: true)
        }

        func packet() -> [Int16]? {
            output.frameLength = 0
            let status = converter.convert(to: output, error: nil) { [input, capture] requested, state in
                let limit = Int(min(requested, input.frameCapacity))
                let n = capture.withLockUnchecked { $0.read(input.floatChannelData![0], limit) }
                guard n > 0 else {
                    state.pointee = .noDataNow
                    return nil
                }
                input.frameLength = AVAudioFrameCount(n)
                state.pointee = .haveData
                return input
            }
            guard status == .haveData || status == .inputRanDry else { return nil }
            let converted = UnsafeBufferPointer(start: output.int16ChannelData![0], count: Int(output.frameLength))
            pending.append(contentsOf: converted)
            guard pending.count >= frames else { return nil }
            let packet = Array(pending.prefix(frames))
            pending.removeFirst(frames)
            return packet
        }
    }

    /// Discard oldest samples on overload so an interrupted link cannot accumulate delay.
    private struct Ring {
        private var samples: [Float]
        private var head = 0
        private var count = 0

        init(capacity: Int) { samples = Array(repeating: 0, count: capacity) }
        mutating func clear() { head = 0; count = 0 }

        mutating func write(_ source: UnsafePointer<Float>, _ length: Int) {
            let capacity = samples.count
            let n = min(length, capacity)
            let input = source.advanced(by: length - n)
            let tail = (head + count) % capacity
            let first = min(n, capacity - tail)
            samples.withUnsafeMutableBufferPointer { buffer in
                let base = buffer.baseAddress!
                base.advanced(by: tail).update(from: input, count: first)
                if n > first { base.update(from: input.advanced(by: first), count: n - first) }
            }
            head = (head + max(0, count + n - capacity)) % capacity
            count = min(capacity, count + n)
        }

        mutating func read(_ destination: UnsafeMutablePointer<Float>, _ limit: Int) -> Int {
            let n = min(limit, count)
            let first = min(n, samples.count - head)
            samples.withUnsafeBufferPointer { buffer in
                let base = buffer.baseAddress!
                destination.update(from: base.advanced(by: head), count: first)
                if n > first { destination.advanced(by: first).update(from: base, count: n - first) }
            }
            head = (head + n) % samples.count
            count -= n
            return n
        }
    }
}
