import AVFoundation
import Combine
import Foundation
import QuartzCore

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

// Audio owns an independent session and queue. A host audio interruption must not
// change the video format. This queue never waits on the video queue or the UI.
final class MovieAudio: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    enum Route { case system, phone, isolated }
    struct Result {
        var signal = false
        var gap = false
        var failed = false
    }
    typealias Report = (MicrophoneState, String, Bool) -> Void
    let meter = RecordingLevel()
    // Share the serial queue across short-lived MovieView instances so an old
    // teardown cannot deactivate the new view's AVAudioSession.
    private static let captureQueue = DispatchQueue(label: "campro.movie.microphone", qos: .userInitiated)
    private let queue = MovieAudio.captureQueue
    private var report: Report?
    private var session: AVCaptureSession?
    private var output: AVCaptureAudioDataOutput?
    private var route = Route.system
    private var generation = 0
    private var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private var changedInput = false
    private var previousInput: AVAudioSessionPortDescription?
    private var lastBuffer = -Double.infinity
    private var lastSignal = -Double.infinity
    private var lastMeter = -Double.infinity
    private var peak: Float = 0
    private var opened = 0.0
    private var lastStatus: MicrophoneState?
    private var lastDetail = ""
    private var routeError: String?
    private var observer: NSObjectProtocol?
    private var target: AVAssetWriterInput?
    private var startTime: CMTime?
    private var lastTime: CMTime?
    private var lastWrite = 0.0
    private var result = Result()
    private var armed = false
    private var preRoll: [(CMSampleBuffer, Bool)] = []

    func start(preferPhone: Bool, report: @escaping Report) {
        queue.async {
            self.releaseInput()
            self.report = report
            let ticket = self.generation
            let route: Route = preferPhone ? .phone : .system
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                self.publish(.checking, "Waiting for microphone permission")
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    guard let self else { return }
                    self.queue.async {
                        guard self.generation == ticket else { return }
                        self.connect(route)
                    }
                }
            } else { self.connect(route) }
        }
    }

    private func publish(_ state: MicrophoneState, _ detail: String, stopTake: Bool = false) {
        guard state != lastStatus || detail != lastDetail || stopTake else { return }
        lastStatus = state
        lastDetail = detail
        report?(state, detail, stopTake)
    }

    private func connect(_ next: Route) {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            publish(.permission, "Microphone permission denied or restricted")
            return
        }
        route = next
        let capture = AVCaptureSession()
        let audio = AVAudioSession.sharedInstance()
        publish(.checking, next == .system ? "Checking audio input" : "Retrying audio input")
        do {
            switch next {
            case .system:
                // Let AVFoundation configure a compatible category and input first.
                previous = (audio.category, audio.mode, audio.categoryOptions)
                capture.automaticallyConfiguresApplicationAudioSession = true
            case .phone:
                capture.automaticallyConfiguresApplicationAudioSession = false
                previous = (audio.category, audio.mode, audio.categoryOptions)
                previousInput = audio.preferredInput
                try audio.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker])
                try audio.setActive(true)
                guard let phone = audio.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
                    retry("No built-in microphone route")
                    return
                }
                try audio.setPreferredInput(phone)
                changedInput = true
            case .isolated:
                capture.usesApplicationAudioSession = false
            }
            guard let device = AVCaptureDevice.default(for: .audio) else {
                retry("No microphone exposed by iOS")
                return
            }
            let source = try AVCaptureDeviceInput(device: device)
            guard capture.canAddInput(source) else { retry("iOS rejected the microphone input"); return }
            capture.addInput(source)
            let samples = AVCaptureAudioDataOutput()
            guard capture.canAddOutput(samples) else { retry("Cannot attach audio output"); return }
            capture.addOutput(samples)
            guard let connection = samples.connection(with: .audio), connection.isEnabled else {
                retry("No active microphone connection")
                return
            }
            output = samples
            session = capture
            samples.setSampleBufferDelegate(self, queue: queue)
            observer = NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                object: capture, queue: nil) { [weak self, weak capture] note in
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
                let detail = error.map { "\($0.localizedDescription) (\($0.code))" } ?? "Microphone interrupted"
                self?.queue.async { [weak self, weak capture] in
                    guard let self, let capture, self.session === capture else { return }
                    self.routeError = detail
                    self.retry(detail)
                }
            }
            capture.startRunning()
            opened = CACurrentMediaTime()
            watch(capture)
        } catch {
            retry("\(error.localizedDescription) (\((error as NSError).code))")
        }
    }

    private func retry(_ detail: String) {
        if armed {
            guard !result.failed else { return }
            result.failed = true
            publish(.noSignal, detail, stopTake: true)
            return
        }
        let next: Route
        switch route {
        case .system: next = .phone
        case .phone: next = .isolated
        case .isolated:
            // Leave a running input attached so it can recover after an interruption.
            publish(lastBuffer.isFinite ? .noSignal : .unavailable, routeError ?? detail)
            return
        }
        releaseInput()
        let ticket = generation
        publish(.checking, detail)
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.generation == ticket else { return }
            self.connect(next)
        }
    }

    private func watch(_ capture: AVCaptureSession) {
        queue.asyncAfter(deadline: .now() + 1) { [weak self, weak capture] in
            guard let self, let capture, self.session === capture else { return }
            let now = CACurrentMediaTime()
            let stalled = now - self.lastBuffer > 2
            if self.armed {
                if self.startTime != nil && now - self.lastWrite > 2 {
                    self.retry("Microphone stopped delivering audio")
                } else if now - self.lastSignal > 3 {
                    self.result.gap = true
                    self.publish(.noSignal, "Microphone signal lost")
                }
            } else if now - self.opened >= 3 {
                if !capture.isRunning || stalled {
                    self.resetMeter()
                    self.retry(capture.isInterrupted ? "Microphone in use by another app" : "No audio packets received")
                } else if now - self.lastSignal > 3 {
                    self.retry("Microphone is returning digital silence")
                }
            }
            if self.session === capture { self.watch(capture) }
        }
    }

    // Snapshot the clock before recording. The writer uses microphone time for
    // both tracks. Reserve a bounded lead-in until the first video frame arrives.
    func arm() -> CMClock? {
        queue.sync {
            let now = CACurrentMediaTime()
            guard !armed, lastStatus == .receiving, let session, session.isRunning, !session.isInterrupted,
                  now - lastBuffer <= 1, now - lastSignal <= 3,
                  let clock = session.synchronizationClock else { return nil }
            result = Result()
            armed = true
            return clock
        }
    }

    func begin(_ input: AVAssetWriterInput, at time: CMTime) {
        queue.async {
            guard self.armed else { return }
            self.startTime = time
            self.target = input
            self.lastWrite = CACurrentMediaTime()
            for (packet, signal) in self.preRoll { self.append(packet, signal: signal) }
            self.preRoll.removeAll(keepingCapacity: true)
        }
    }

    // A synchronous fence ensures the last append has returned before the video
    // queue marks either writer input finished. No worker holds a writer afterward.
    @discardableResult func finish() -> Result {
        queue.sync {
            target = nil
            armed = false
            startTime = nil
            lastTime = nil
            preRoll.removeAll(keepingCapacity: true)
            return result
        }
    }

    private func append(_ sample: CMSampleBuffer, signal: Bool) {
        guard let target, let startTime, !result.failed else { return }
        let time = sample.presentationTimeStamp
        guard time.isNumeric, time >= startTime else { return }
        if let lastTime, time <= lastTime { return }
        guard target.isReadyForMoreMediaData else { result.gap = true; return }
        guard target.append(sample) else { retry("Audio write failed"); return }
        lastTime = time
        lastWrite = CACurrentMediaTime()
        result.signal = result.signal || signal
    }

    func captureOutput(_ sender: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard sender === output, CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetNumSamples(sampleBuffer) > 0 else { return }
        let signal = measure(sampleBuffer, connection: connection, now: CACurrentMediaTime())
        if signal && lastStatus != .receiving && !(armed && result.failed) {
            routeError = nil
            let name = route == .isolated ? "Private audio session" :
                (AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? "Microphone")
            publish(.receiving, name)
        }
        guard armed, !result.failed else { return }
        if target != nil { append(sampleBuffer, signal: signal) }
        else {
            if preRoll.count == 8 { preRoll.removeFirst() }
            preRoll.append((sampleBuffer, signal))
        }
    }

    func playback() {
        queue.async {
            self.releaseInput()
            let audio = AVAudioSession.sharedInstance()
            self.previous = (audio.category, audio.mode, audio.categoryOptions)
            do {
                try audio.setCategory(.playback, mode: .moviePlayback)
                try audio.setActive(true)
            } catch { self.restore() }
        }
    }

    private func restore() {
        guard let previous else { return }
        let audio = AVAudioSession.sharedInstance()
        if changedInput { try? audio.setPreferredInput(previousInput) }
        changedInput = false
        previousInput = nil
        try? audio.setActive(false, options: [.notifyOthersOnDeactivation])
        try? audio.setCategory(previous.0, mode: previous.1, options: previous.2)
        self.previous = nil
    }

    func close() {
        queue.async {
            self.report = nil
            self.releaseInput()
        }
    }

    private func resetMeter() {
        peak = 0
        DispatchQueue.main.async { [meter] in if meter.value != 0 { meter.value = 0 } }
    }

    private func releaseInput() {
        generation &+= 1
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        output?.setSampleBufferDelegate(nil, queue: nil)
        session?.stopRunning()
        output = nil
        session = nil
        restore()
        lastStatus = nil
        routeError = nil
        lastBuffer = -.infinity
        lastSignal = -.infinity
        lastMeter = -.infinity
        resetMeter()
    }

    // Distinguish a quiet room from a pipeline delivering exact digital zeros.
    // AVCapture normally supplies linear PCM. Never retain a pointer to its data.
    private func measure(_ sample: CMSampleBuffer, connection: AVCaptureConnection, now: Double) -> Bool {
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
            DispatchQueue.main.async { [meter] in if meter.value != level { meter.value = level } }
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
        } else if stream.mBitsPerChannel == 32 && stream.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0 {
            for i in 0..<min(4096, length / 4) {
                peak = max(peak, abs(Float(data.loadUnaligned(fromByteOffset: i*4, as: Int32.self))) / 2_147_483_648)
            }
        } else { return nil }
        return peak.isFinite ? peak : nil
    }
}

enum MovieFormat {
    static let speeds = [24, 25, 30, 50, 60, 120, 240]

    // Clamp only to a reported boundary within 0.2% (e.g. 59.94 or 119.88).
    // Never pass a nominal 1/60 to a device whose shortest duration is 1001/60000.
    static func step(_ format: AVCaptureDevice.Format, fps: Int, native: Bool) -> CMTime? {
        let ideal = CMTime(value: 1, timescale: CMTimeScale(fps))
        var cinema: AVFrameRateRange?
        if native {
            guard #available(iOS 26.0, *), format.isCinematicVideoCaptureSupported,
                  let range = format.videoFrameRateRangeForCinematicVideo else { return nil }
            cinema = range
        }
        var nearest: CMTime?
        var distance = Double.infinity
        for range in format.videoSupportedFrameRateRanges {
            let lower = max(range.minFrameDuration, cinema?.minFrameDuration ?? range.minFrameDuration)
            let upper = min(range.maxFrameDuration, cinema?.maxFrameDuration ?? range.maxFrameDuration)
            guard lower.isNumeric, upper.isNumeric, lower > .zero, upper >= lower else { continue }
            let span = min(upper, max(lower, ideal))
            if span == ideal { return ideal }
            let error = abs(1 / span.seconds - Double(fps))
            if error <= Double(fps) * 0.002 && error < distance {
                nearest = span
                distance = error
            }
        }
        return nearest
    }

    struct Catalog {
        let owner: AVCaptureDevice
        var hd: [Int: AVCaptureDevice.Format] = [:]
        var uhd: [Int: AVCaptureDevice.Format] = [:]

        // Inspect each format once per camera, rather than rescanning for every
        // menu entry whenever the user changes speed or returns from the gallery.
        init(_ device: AVCaptureDevice, native: Bool) {
            owner = device
            var costs = [Int: Double]()
            for format in device.formats {
                let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                let ultra = size.width == 3840 && size.height == 2160
                let full = size.width == 1920 && size.height == 1080
                let compact = size.width == 1280 && size.height == 720
                guard full || (!native && (compact || ultra)),
                      !format.unsupportedCaptureOutputClasses.contains(where: { $0 == AVCaptureVideoDataOutput.self })
                else { continue }
                let pixel = CMFormatDescriptionGetMediaSubType(format.formatDescription)
                let sdr = pixel == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                          pixel == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                let top = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 240
                let cost = (compact ? 1000.0 : 0.0) + (sdr ? 0.0 : 500.0) + top + (format.isVideoBinned ? 60 : 0)
                for fps in MovieFormat.speeds where (!ultra || fps <= 60) && (!native || fps <= 30) {
                    let key = ultra ? -fps : fps
                    guard cost < (costs[key] ?? .infinity),
                          MovieFormat.step(format, fps: fps, native: native) != nil else { continue }
                    costs[key] = cost
                    if ultra { uhd[fps] = format } else { hd[fps] = format }
                }
            }
        }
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
        guard !videos.isEmpty, outputDuration.isNumeric,
              abs(outputDuration.seconds - length.seconds) < 0.15 else { throw Failure.export }
        if expectAudio {
            let tracks = try await check.loadTracks(withMediaType: .audio)
            guard !tracks.isEmpty else { throw Failure.invalidTrack }
        }
        // Only replace the original once the processed clip has passed validation.
        _ = try FileManager.default.replaceItemAt(url, withItemAt: output)
    }
}
