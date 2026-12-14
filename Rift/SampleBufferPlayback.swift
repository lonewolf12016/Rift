#if RIFT_MKV_REMUX
import AVFoundation
#if os(tvOS)
import AVKit
#endif
import CoreAudioTypes
import Foundation
import SwiftUI

@MainActor
final class SampleBufferPlayback {
    static var hasAirPlayOutput: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }

    #if os(tvOS) || (os(iOS) && !targetEnvironment(macCatalyst))
    private static var awakePlayers = 0
    private static var previousIdleTimerDisabled = false
    private var holdsIdleTimer = false
    #endif

    let layer = AVSampleBufferDisplayLayer()
    private let audio = AVSampleBufferAudioRenderer()
    private let clock = AVSampleBufferRenderSynchronizer()
    private let pump: SampleBufferPump
    private let start: Double
    private let expectsCompleteStream: Bool
    private var primed = false
    private static var activeAudioPlayers = 0
    private var activatedAudio = false
    private var couldNotActivateAudio = false
    private var prematureEnd = false
    private(set) var ended = false

    init(url: URL, plan: LocalMKVPlayback.Plan, start: Double, largerSequentialReads: Bool) {
        self.start = start
        expectsCompleteStream = !url.isFileURL
        layer.videoGravity = .resizeAspect
        let video = layer.sampleBufferRenderer
        pump = SampleBufferPump(url: url, plan: plan, start: start, video: video, audio: audio,
                                largerSequentialReads: largerSequentialReads)
        clock.addRenderer(video)
        clock.addRenderer(audio)
        clock.delaysRateChangeUntilHasSufficientMediaData = false
        clock.setRate(0, time: CMTime(seconds: start, preferredTimescale: 600_000))
        pump.begin()
    }

    var position: Double { primed ? clock.currentTime().seconds : start }
    var isPlaying: Bool { clock.rate > 0 }
    var isReady: Bool { primed }
    var dimensions: CGSize { pump.snapshot.dimensions }
    var duration: Double? { pump.snapshot.duration }
    var channels: Int { pump.snapshot.channels }
    func takeReadRecovery() -> RangedMediaReader.Recovery? { pump.takeReadRecovery() }
    var hdrTransfer: String? {
        if let buffer = layer.sampleBufferRenderer.displayedPixelBuffer(),
           let transfer = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String {
            if transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String { return "PQ" }
            if transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String { return "HLG" }
        }
        return pump.snapshot.hdrTransfer
    }
    var failed: Bool {
        failureReason != nil
    }
    var inputFailed: Bool {
        expectsCompleteStream && (prematureEnd || pump.snapshot.failureCode == -EIO)
    }
    var failureReason: String? {
        if prematureEnd { return "Input ended before the reported duration" }
        if couldNotActivateAudio { return "Could not activate audio output" }
        if let code = pump.snapshot.failureCode {
            return pump.readFailure.map { "FFmpeg \(code) · \($0)" } ?? "FFmpeg \(code)"
        }
        if layer.sampleBufferRenderer.status == .failed { return "Video renderer failed" }
        if audio.status == .failed { return "Audio renderer failed" }
        return nil
    }

    #if os(tvOS)
    func makeDisplayCriteria() -> AVDisplayCriteria? {
        let state = pump.snapshot
        guard let format = state.displayFormat, state.frameRate > 0, state.frameRate <= 120 else { return nil }
        return AVDisplayCriteria(refreshRate: Float(state.frameRate), formatDescription: format)
    }
    #endif

    func update(autoplay: Bool, rate: Float) {
        let state = pump.snapshot
        if !primed, (state.audioEnd > start || state.inputEnded), state.videoEnd > start { primed = true }
        guard primed, !ended, !failed else { return }
        let elapsed = position
        let end = max(state.videoEnd, state.audioEnd)
        if state.finished && elapsed >= end {
            if expectsCompleteStream, let duration = state.duration, duration - end > 15 {
                prematureEnd = true
                clock.rate = 0
                return
            }
            ended = true
            clock.rate = 0
            keepDisplayAwake(false)
            releaseAudio()
            return
        }
        let ahead = min(state.videoEnd, state.audioEnd) - elapsed
        let resume = state.inputEnded || ahead > (isPlaying ? 0.03 : 0.22)
        let nextRate: Float = autoplay && resume ? rate : 0
        if nextRate > 0, !activatedAudio {
            do {
                if Self.activeAudioPlayers == 0 {
                    let session = AVAudioSession.sharedInstance()
                    if session.category != .playback || session.mode != .moviePlayback {
                        try session.setCategory(.playback, mode: .moviePlayback)
                    }
                    try session.setActive(true)
                }
                Self.activeAudioPlayers += 1
                activatedAudio = true
            } catch {
                couldNotActivateAudio = true
                return
            }
        }
        if clock.rate != nextRate { clock.rate = nextRate }
        keepDisplayAwake(autoplay)
    }

    func stop() {
        keepDisplayAwake(false)
        pump.cancel()
        clock.rate = 0
        audio.flush()
        releaseAudio()
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    private func releaseAudio() {
        guard activatedAudio else { return }
        activatedAudio = false
        Self.activeAudioPlayers -= 1
        if Self.activeAudioPlayers == 0 {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func keepDisplayAwake(_ awake: Bool) {
        #if os(tvOS) || (os(iOS) && !targetEnvironment(macCatalyst))
        guard awake != holdsIdleTimer else { return }
        holdsIdleTimer = awake
        if awake {
            if Self.awakePlayers == 0 {
                Self.previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
                UIApplication.shared.isIdleTimerDisabled = true
            }
            Self.awakePlayers += 1
        } else {
            Self.awakePlayers -= 1
            if Self.awakePlayers == 0 { UIApplication.shared.isIdleTimerDisabled = Self.previousIdleTimerDisabled }
        }
        #endif
    }
}

struct SampleBufferSurface: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    #if os(tvOS)
    var displayCriteria: AVDisplayCriteria? = nil
    #endif

    final class Surface: UIView {
        #if os(tvOS)
        var displayCriteria: AVDisplayCriteria? {
            didSet { applyDisplayCriteria() }
        }
        private weak var displayManager: AVDisplayManager?
        private var previousCriteria: AVDisplayCriteria?
        private var appliedCriteria: AVDisplayCriteria?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyDisplayCriteria()
        }

        func restoreDisplayCriteria() {
            if let displayManager, let appliedCriteria, displayManager.preferredDisplayCriteria == appliedCriteria {
                displayManager.preferredDisplayCriteria = previousCriteria
            }
            displayManager = nil
            previousCriteria = nil
            appliedCriteria = nil
        }

        private func applyDisplayCriteria() {
            guard let manager = window?.avDisplayManager, manager.isDisplayCriteriaMatchingEnabled, let displayCriteria else {
                restoreDisplayCriteria()
                return
            }
            if displayManager !== manager {
                restoreDisplayCriteria()
                displayManager = manager
                previousCriteria = manager.preferredDisplayCriteria
            }
            guard appliedCriteria != displayCriteria else { return }
            manager.preferredDisplayCriteria = displayCriteria
            appliedCriteria = manager.preferredDisplayCriteria
        }
        #endif

        override func layoutSubviews() {
            super.layoutSubviews()
            for layer in self.layer.sublayers ?? [] { layer.frame = bounds }
        }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.backgroundColor = .black
        view.layer.addSublayer(layer)
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        if layer.superlayer !== view.layer {
            view.layer.sublayers?.forEach { $0.removeFromSuperlayer() }
            view.layer.addSublayer(layer)
            view.setNeedsLayout()
        }
        #if os(tvOS)
        view.displayCriteria = displayCriteria
        #endif
    }

    #if os(tvOS)
    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.restoreDisplayCriteria()
    }
    #endif
}

private final class SampleBufferPump: @unchecked Sendable {
    struct Snapshot {
        var dimensions = CGSize.zero
        var hdrTransfer: String?
        #if os(tvOS)
        var displayFormat: CMFormatDescription?
        var frameRate = 0.0
        #endif
        var duration: Double?
        var channels = 0
        var videoEnd = -Double.infinity
        var audioEnd = -Double.infinity
        var inputEnded = false
        var finished = false
        var failureCode: Int32?
    }

    private struct PendingSample {
        let buffer: CMSampleBuffer
        let end: Double
        let bytes: Int
    }

    private let reader: RangedMediaReader
    private let plan: LocalMKVPlayback.Plan
    private let start: Double
    private let video: AVSampleBufferVideoRenderer
    private let audio: AVSampleBufferAudioRenderer
    private let lock = NSLock()
    private let drainTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "Rift sample buffer delivery"))
    private var state = Snapshot()
    private var cancelled = false
    private var pendingVideo: [PendingSample] = []
    private var pendingAudio: [PendingSample] = []
    private var pendingBytes = 0
    // Format descriptions are created and used only on the demux worker.
    private var videoFormat: CMVideoFormatDescription?
    private var audioFormat: CMAudioFormatDescription?

    init(url: URL, plan: LocalMKVPlayback.Plan, start: Double,
         video: AVSampleBufferVideoRenderer, audio: AVSampleBufferAudioRenderer, largerSequentialReads: Bool) {
        reader = RangedMediaReader(source: url, largerSequentialReads: largerSequentialReads)
        self.plan = plan
        self.start = start
        self.video = video
        self.audio = audio
    }

    var snapshot: Snapshot {
        lock.withLock {
            var result = state
            result.finished = state.inputEnded && pendingVideo.isEmpty && pendingAudio.isEmpty
            return result
        }
    }

    var readFailure: String? { reader.failureDescription }
    func takeReadRecovery() -> RangedMediaReader.Recovery? { reader.takeRecovery() }

    func begin() {
        drainTimer.setEventHandler { [weak self] in self?.drain() }
        drainTimer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(4))
        drainTimer.activate()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = riftReadSamples(Unmanaged.passUnretained(self).toOpaque(), plan.index, plan.channels, start,
                                         Self.read, Self.seek, Self.timeline, Self.format, Self.picture, Self.pcm)
            lock.withLock {
                if !cancelled {
                    state.inputEnded = result >= 0
                    state.failureCode = result < 0 ? result : nil
                }
            }
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            pendingAudio.removeAll()
            pendingVideo.removeAll()
            pendingBytes = 0
        }
        drainTimer.cancel()
        reader.cancel()
    }

    private static func pump(_ context: UnsafeMutableRawPointer?) -> SampleBufferPump? {
        context.map { Unmanaged<SampleBufferPump>.fromOpaque($0).takeUnretainedValue() }
    }

    private static let read: RiftRemuxRead = { context, data, size in
        guard let pump = pump(context), let data else { return -5 }
        return pump.reader.read(data, count: Int(size))
    }

    private static let seek: RiftRemuxSeek = { context, offset, whence in
        pump(context)?.reader.seek(offset, whence: whence) ?? -5
    }

    private static let timeline: RiftRemuxTimeline = { context, _, duration in
        guard let pump = pump(context) else { return }
        pump.lock.withLock { pump.state.duration = duration > 0 ? duration : nil }
    }

    private static let format: RiftSampleVideoFormat = { context, config, size, width, height, primaries, transfer, matrix, full, frameRate in
        guard let pump = pump(context), let config, (1...65_536).contains(size),
              (1...8192).contains(width), (1...8192).contains(height) else { return 0 }
        var extensions = parameterSetColor(config, count: Int(size))
        extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] = ["hvcC": Data(bytes: config, count: Int(size))]
        if full != 0 { extensions[kCMFormatDescriptionExtension_FullRangeVideo as String] = true }
        if primaries == 9 { extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] = kCVImageBufferColorPrimaries_ITU_R_2020 }
        if transfer == 16 { extensions[kCMFormatDescriptionExtension_TransferFunction as String] = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ }
        if transfer == 18 { extensions[kCMFormatDescriptionExtension_TransferFunction as String] = kCVImageBufferTransferFunction_ITU_R_2100_HLG }
        if matrix == 9 { extensions[kCMFormatDescriptionExtension_YCbCrMatrix as String] = kCVImageBufferYCbCrMatrix_ITU_R_2020 }
        guard CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_HEVC,
                                             width: width, height: height, extensions: extensions as CFDictionary,
                                             formatDescriptionOut: &pump.videoFormat) == 0 else { return 0 }
        pump.lock.withLock {
            pump.state.dimensions = CGSize(width: Int(width), height: Int(height))
            let function = extensions[kCMFormatDescriptionExtension_TransferFunction as String] as? String
            if function == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String { pump.state.hdrTransfer = "PQ" }
            if function == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String { pump.state.hdrTransfer = "HLG" }
            #if os(tvOS)
            pump.state.displayFormat = pump.videoFormat
            pump.state.frameRate = frameRate
            #endif
        }
        return 1
    }

    private static func parameterSetColor(_ config: UnsafePointer<UInt8>, count: Int) -> [String: Any] {
        guard count >= 23 else { return [:] }
        let headerLength = Int32(config[21] & 3) + 1
        guard headerLength != 3 else { return [:] }
        var position = 23
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        for _ in 0..<config[22] {
            guard count - position >= 3 else { return [:] }
            let type = config[position] & 63
            let units = Int(config[position + 1]) * 256 + Int(config[position + 2])
            position += 3
            for _ in 0..<units {
                guard count - position >= 2 else { return [:] }
                let size = Int(config[position]) * 256 + Int(config[position + 1])
                position += 2
                guard size > 0, size <= count - position else { return [:] }
                if (32...34).contains(type) {
                    pointers.append(config.advanced(by: position))
                    sizes.append(size)
                }
                position += size
            }
        }
        guard pointers.count >= 3 else { return [:] }
        var description: CMFormatDescription?
        guard CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: pointers.count,
                                                                  parameterSetPointers: &pointers, parameterSetSizes: &sizes,
                                                                  nalUnitHeaderLength: headerLength, extensions: nil,
                                                                  formatDescriptionOut: &description) == 0,
              let description else { return [:] }
        let keys = [kCMFormatDescriptionExtension_ColorPrimaries, kCMFormatDescriptionExtension_TransferFunction,
                    kCMFormatDescriptionExtension_YCbCrMatrix, kCMFormatDescriptionExtension_FullRangeVideo]
        return Dictionary(uniqueKeysWithValues: keys.compactMap { key in
            CMFormatDescriptionGetExtension(description, extensionKey: key).map { (key as String, $0) }
        })
    }

    private static let picture: RiftSampleVideo = { context, data, size, pts, dts, duration, key in
        guard let pump = pump(context), let format = pump.videoFormat, let data, pts.isFinite,
              (1...32 * 1024 * 1024).contains(size) else { return 0 }
        let timing = CMSampleTimingInfo(duration: duration > 0 ? time(duration) : .invalid,
                                        presentationTimeStamp: time(pts), decodeTimeStamp: time(dts))
        guard let sample = sample(data, bytes: Int(size), format: format, count: 1, stride: Int(size), timing: timing) else { return 0 }
        setAttachment(kCMSampleAttachmentKey_NotSync, value: key == 0, on: sample)
        if pts < pump.start { setAttachment(kCMSampleAttachmentKey_DoNotDisplay, value: true, on: sample) }
        return pump.enqueue(sample, until: pts + max(duration, 0.001), video: true) ? 1 : 0
    }

    private static let pcm: RiftSamplePCM = { context, data, frames, rate, channels, mask, pts in
        guard let pump = pump(context), let data, frames > 0, (1...8).contains(channels), rate > 0 else { return 0 }
        let bytesPerFrame = Int(channels) * MemoryLayout<Float>.size
        if pump.audioFormat == nil {
            pump.audioFormat = makeAudioFormat(rate: rate, channels: channels, mask: mask, stride: bytesPerFrame)
            pump.lock.withLock { pump.state.channels = Int(channels) }
        }
        guard let format = pump.audioFormat else { return 0 }
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: rate),
                                        presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: rate), decodeTimeStamp: .invalid)
        guard let sample = sample(data, bytes: Int(frames) * bytesPerFrame, format: format, count: Int(frames),
                                  stride: bytesPerFrame, timing: timing) else { return 0 }
        return pump.enqueue(sample, until: pts + Double(frames) / Double(rate), video: false) ? 1 : 0
    }

    private func enqueue(_ sample: CMSampleBuffer, until end: Double, video isVideo: Bool) -> Bool {
        let bytes = CMSampleBufferGetTotalSampleSize(sample)
        let entry = PendingSample(buffer: sample, end: end, bytes: bytes)
        // Matroska may deliver a burst of video before the matching audio packets. A full
        // Apple renderer must not stop demuxing the other track while the clock primes.
        while true {
            let enqueued: Bool? = lock.withLock {
                if cancelled || video.status == .failed || audio.status == .failed { return false }
                guard pendingBytes + bytes <= 64 * 1024 * 1024,
                      pendingVideo.count < 256, pendingAudio.count < 512 else { return nil }
                pendingBytes += bytes
                if isVideo { pendingVideo.append(entry) } else { pendingAudio.append(entry) }
                return true
            }
            if let enqueued { return enqueued }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    private func drain() {
        lock.withLock {
            guard !cancelled else { return }
            while !pendingVideo.isEmpty, video.isReadyForMoreMediaData {
                let sample = pendingVideo.removeFirst()
                pendingBytes -= sample.bytes
                video.enqueue(sample.buffer)
                state.videoEnd = max(sample.end, state.videoEnd)
            }
            while !pendingAudio.isEmpty, audio.isReadyForMoreMediaData {
                let sample = pendingAudio.removeFirst()
                pendingBytes -= sample.bytes
                audio.enqueue(sample.buffer)
                state.audioEnd = max(sample.end, state.audioEnd)
            }
        }
    }

    private static func time(_ seconds: Double) -> CMTime {
        seconds.isFinite ? CMTime(seconds: seconds, preferredTimescale: 600_000) : .invalid
    }

    private static func sample(_ data: UnsafeRawPointer, bytes: Int, format: CMFormatDescription,
                               count: Int, stride: Int, timing: CMSampleTimingInfo) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == 0, let block,
              CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) == 0 else { return nil }
        var result: CMSampleBuffer?
        var timing = timing
        var size = stride
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
                                        sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &result) == 0 else { return nil }
        return result
    }

    private static func setAttachment(_ key: CFString, value: Bool, on sample: CMSampleBuffer) {
        guard let array = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
              let entry = CFArrayGetValueAtIndex(array, 0) else { return }
        let dictionary = Unmanaged<CFMutableDictionary>.fromOpaque(entry).takeUnretainedValue()
        CFDictionarySetValue(dictionary, Unmanaged.passUnretained(key).toOpaque(),
                             Unmanaged.passUnretained(value ? kCFBooleanTrue : kCFBooleanFalse).toOpaque())
    }

    private static func makeAudioFormat(rate: Int32, channels: Int32, mask: UInt64, stride: Int) -> CMAudioFormatDescription? {
        // FFmpeg's native order is ascending channel-mask bit order. Name each speaker explicitly.
        let hasSides = mask & ((1 << 9) | (1 << 10)) != 0
        let rearLeft = hasSides ? kAudioChannelLabel_RearSurroundLeft : kAudioChannelLabel_LeftSurround
        let rearRight = hasSides ? kAudioChannelLabel_RearSurroundRight : kAudioChannelLabel_RightSurround
        let speakers: [Int: AudioChannelLabel] = [
            0: kAudioChannelLabel_Left, 1: kAudioChannelLabel_Right, 2: kAudioChannelLabel_Center,
            3: kAudioChannelLabel_LFEScreen, 4: rearLeft, 5: rearRight, 8: kAudioChannelLabel_CenterSurround,
            9: kAudioChannelLabel_LeftSurround, 10: kAudioChannelLabel_RightSurround
        ]
        let labels = (0..<64).filter { (mask & (1 << $0)) != 0 }.compactMap { speakers[$0] }
        guard labels.count == Int(channels) else { return nil }
        let descriptionOffset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
        let size = descriptionOffset + labels.count * MemoryLayout<AudioChannelDescription>.stride
        let storage = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioChannelLayout>.alignment)
        defer { storage.deallocate() }
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let layout = storage.assumingMemoryBound(to: AudioChannelLayout.self)
        layout.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
        layout.pointee.mNumberChannelDescriptions = UInt32(labels.count)
        let descriptions = storage.advanced(by: descriptionOffset).assumingMemoryBound(to: AudioChannelDescription.self)
        for (index, label) in labels.enumerated() { descriptions[index].mChannelLabel = label }
        var asbd = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
                                              mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                              mBytesPerPacket: UInt32(stride), mFramesPerPacket: 1, mBytesPerFrame: UInt32(stride),
                                              mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: size, layout: layout,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                             formatDescriptionOut: &format) == 0 else { return nil }
        return format
    }
}
#endif
