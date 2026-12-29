import AVFoundation
import Combine
import Foundation

// Only the small meter redraws at 8 Hz. The rest of MovieView observes changes of state.
final class RecordingLevel: ObservableObject {
    @Published var value: Float = 0
}

enum MicrophoneState: Equatable {
    case muted, checking, receiving, permission, unavailable, noSignal

    var explanation: String {
        switch self {
        case .muted: return "Microphone off"
        case .checking: return "Checking microphone…"
        case .receiving: return "Receiving microphone audio"
        case .permission: return "Allow microphone access in Settings. If you run CamPro in LiveContainer, check microphone access for LiveContainer."
        case .unavailable: return "Microphone busy or unavailable. End other recordings and retry."
        case .noSignal: return "No microphone signal. Check the input or disconnect your headset and retry."
        }
    }
}

// This object belongs to the session queue. If another app inside a host has left
// its shared AVAudioSession unsuitable for recording, retry with an isolated route.
final class MovieAudio {
    enum Route { case shared, isolated, disabled }
    var route = Route.shared
    private var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private(set) var lastBuffer = -Double.infinity
    private(set) var lastSignal = -Double.infinity
    private var lastMeter = -Double.infinity
    private var peak: Float = 0
    let meter = RecordingLevel()

    func configure(_ capture: AVCaptureSession) {
        if route == .shared {
            let audio = AVAudioSession.sharedInstance()
            previous = (audio.category, audio.mode, audio.categoryOptions)
            do {
                try audio.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker])
                try audio.setActive(true)
                capture.usesApplicationAudioSession = true
                capture.automaticallyConfiguresApplicationAudioSession = false
                return
            } catch {
                restore()
                route = .isolated
            }
        }
        if route == .isolated { capture.usesApplicationAudioSession = false }
    }

    func playback() {
        let audio = AVAudioSession.sharedInstance()
        previous = (audio.category, audio.mode, audio.categoryOptions)
        do {
            try audio.setCategory(.playback, mode: .moviePlayback)
            try audio.setActive(true)
        } catch { restore() }
    }

    private func restore() {
        guard let previous else { return }
        let audio = AVAudioSession.sharedInstance()
        try? audio.setActive(false, options: [.notifyOthersOnDeactivation])
        try? audio.setCategory(previous.0, mode: previous.1, options: previous.2)
        self.previous = nil
    }

    func close() {
        restore()
        lastBuffer = -.infinity
        lastSignal = -.infinity
        lastMeter = -.infinity
        peak = 0
        DispatchQueue.main.async { [meter] in meter.value = 0 }
    }

    // Distinguish a quiet room from a pipeline delivering exact digital zeros.
    // AVCapture normally supplies linear PCM. Never retain a pointer to its data.
    func measure(_ sample: CMSampleBuffer, connection: AVCaptureConnection, now: Double) -> Bool {
        guard CMSampleBufferGetNumSamples(sample) > 0 else { return false }
        lastBuffer = now
        let amplitude: Float
        if let value = Self.peakPCM(sample) {
            amplitude = value
        } else if let db = connection.audioChannels.first?.averagePowerLevel, db.isFinite, db > -150 {
            amplitude = powf(10, db / 20)
        } else { amplitude = 0 }
        if amplitude > 0 { lastSignal = now }
        peak = max(peak, amplitude)
        if now - lastMeter >= 0.125 {
            let level = min(1, max(0, (20 * log10f(max(0.000001, peak)) + 60) / 60))
            DispatchQueue.main.async { [meter] in meter.value = level }
            peak = 0
            lastMeter = now
        }
        return amplitude > 0
    }

    private static func peakPCM(_ sample: CMSampleBuffer) -> Float? {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              stream.mFormatID == kAudioFormatLinearPCM,
              let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var bytes: UnsafeMutablePointer<Int8>?
        var length = 0
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &length,
                                          totalLengthOut: nil, dataPointerOut: &bytes) == noErr,
              let bytes, length > 0 else { return nil }
        let data = UnsafeRawPointer(bytes)
        var peak: Float = 0
        if stream.mBitsPerChannel == 16 && stream.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0 {
            for i in 0..<min(4096, length / 2) {
                peak = max(peak, abs(Float(data.loadUnaligned(fromByteOffset: i*2, as: Int16.self))) / 32768)
            }
        } else if stream.mBitsPerChannel == 32 && stream.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
            for i in 0..<min(4096, length / 4) {
                peak = max(peak, abs(data.loadUnaligned(fromByteOffset: i*4, as: Float.self)))
            }
        } else { return nil }
        return peak
    }
}

enum MovieFormat {
    static let speeds = [24, 25, 30, 50, 60, 120, 240]

    static func supports(_ format: AVCaptureDevice.Format, fps: Int, native: Bool = false) -> Bool {
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        func matches(_ range: AVFrameRateRange) -> Bool {
            range.minFrameDuration <= duration && duration <= range.maxFrameDuration
        }
        guard format.videoSupportedFrameRateRanges.contains(where: matches) else { return false }
        if !native { return true }
        guard #available(iOS 26.0, *), format.isCinematicVideoCaptureSupported,
              let range = format.videoFrameRateRangeForCinematicVideo else { return false }
        return matches(range)
    }

    // Prefer the lowest-bandwidth SDR format at the requested size and rate.
    // Do not ask a 30 fps preset to run at 60 or higher.
    static func select(_ device: AVCaptureDevice, fps: Int, native: Bool, ultra: Bool = false) -> AVCaptureDevice.Format? {
        var best: AVCaptureDevice.Format?
        var bestCost = Double.infinity
        for format in device.formats {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let matches: Bool
            if ultra { matches = size.width == 3840 && size.height == 2160 && !native && fps <= 60 }
            else {
                matches = (size.width == 1920 && size.height == 1080) ||
                          (!native && size.width == 1280 && size.height == 720)
            }
            guard matches, supports(format, fps: fps, native: native) else { continue }
            let pixel = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let sdr = pixel == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                      pixel == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            if ultra && !sdr { continue }
            let top = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 240
            let cost = (size.width == 1280 ? 1000.0 : 0.0) + (sdr ? 0.0 : 500.0) + top + (format.isVideoBinned ? 60 : 0)
            if cost < bestCost { best = format; bestCost = cost }
        }
        return best
    }
}

enum MotionShutter: String, CaseIterable {
    case auto = "Auto", half = "180°", quarter = "90°", mains = "1/50", short = "1/100"

    func denominator(fps: Int) -> Int {
        switch self {
        case .auto: return 0
        case .half: return fps * 2
        case .quarter: return fps * 4
        case .mains: return 50
        case .short: return 100
        }
    }

    func exposure(_ format: AVCaptureDevice.Format, fps: Int) -> CMTime? {
        let divisor = denominator(fps: fps)
        guard divisor >= fps, divisor > 0 else { return nil }
        let span = CMTime(value: 1, timescale: CMTimeScale(divisor))
        guard format.minExposureDuration <= span, span <= format.maxExposureDuration else { return nil }
        return span
    }
}

enum SlowMovie {
    enum Failure: Error { case invalidTrack, unavailable, export }

    // Record the high-rate source first. Stretch audio and video together only
    // after capture so the encoder never waits for frame processing or resampling.
    private static func insert(_ span: CMTimeRange, asset: AVAsset, into movie: AVMutableComposition) throws {
        try movie.insertTimeRange(span, of: asset, at: .zero)
    }

    static func render(_ url: URL, factor: Int, expectAudio: Bool) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        guard [2, 4, 8].contains(factor), duration.isNumeric, duration > .zero else { throw Failure.invalidTrack }
        let movie = AVMutableComposition()
        let span = CMTimeRange(start: .zero, duration: duration)
        try insert(span, asset: asset, into: movie)
        let length = CMTimeMultiply(duration, multiplier: Int32(factor))
        movie.scaleTimeRange(span, toDuration: length)
        guard let track = try await movie.loadTracks(withMediaType: .video).first else { throw Failure.invalidTrack }
        let size = try await track.load(.naturalSize)
        guard size.width > 0, size.height > 0 else { throw Failure.invalidTrack }
        let video = AVMutableVideoComposition()
        video.renderSize = size
        video.frameDuration = CMTime(value: 1, timescale: 30)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: length)
        instruction.layerInstructions = [AVMutableVideoCompositionLayerInstruction(assetTrack: track)]
        video.instructions = [instruction]
        let destination = url.deletingLastPathComponent().appendingPathComponent("Converting", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let output = destination.appendingPathComponent(url.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: output) }
        guard let exporter = AVAssetExportSession(asset: movie, presetName: AVAssetExportPresetHighestQuality) else {
            throw Failure.unavailable
        }
        exporter.outputURL = output
        exporter.outputFileType = .mov
        exporter.videoComposition = video
        exporter.audioTimePitchAlgorithm = .varispeed
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously { done.resume() }
        }
        guard exporter.status == .completed else { throw Failure.export }
        let check = AVURLAsset(url: output)
        let outputDuration = try await check.load(.duration)
        let videos = try await check.loadTracks(withMediaType: .video)
        guard !videos.isEmpty, abs(outputDuration.seconds - length.seconds) < 0.15 else { throw Failure.export }
        if expectAudio {
            let tracks = try await check.loadTracks(withMediaType: .audio)
            guard !tracks.isEmpty else { throw Failure.invalidTrack }
        }
        // Only replace the original once the processed clip has passed validation.
        _ = try FileManager.default.replaceItemAt(url, withItemAt: output)
    }
}
