import AVFoundation
import CoreImage
import ImageIO
import Photos
import UIKit

enum StillCrop: String, CaseIterable {
    case original = "Original", portrait = "9:16", square = "1:1", print = "4:5", screen = "16:9", scope = "2.39"
    var ratio: CGFloat? {
        switch self {
        case .original: return nil
        case .square: return 1
        case .portrait: return 9.0/16.0
        case .print: return 0.8
        case .screen: return 16.0/9.0
        case .scope: return 2.39
        }
    }
}

struct EditGrade: Equatable {
    var film = FilmPrint.clean
    var intensity = 0.75
    var light = 0.0
    var contrast = 0.0
    var highlights = 0.0
    var warmth = 0.0
    var colour = 0.0
    var crop = StillCrop.original
    var turns = 0
    var mirror = false
    var offset = 0.0
    var shadows = 0.0
    var vibrance = 0.0
    var vignette = 0.0
    var cube: ColorCube?
    var mix = 1.0

    var transforms: Bool { turns != 0 || mirror || crop != .original }

    func outputSize(_ original: CGSize, video: Bool) -> CGSize {
        let w = turns.isMultiple(of: 2) ? original.width : original.height
        let h = turns.isMultiple(of: 2) ? original.height : original.width
        let ratio = crop.ratio ?? w / max(1, h)
        let step: CGFloat = video ? 2 : 1
        return CGSize(width: max(step, floor(min(w, h * ratio) / step + 0.00001) * step),
                      height: max(step, floor(min(h, w / ratio) / step + 0.00001) * step))
    }

    var needsColour: Bool {
        (film != .clean && intensity > 0) || light != 0 || contrast != 0 ||
            highlights != 0 || warmth != 0 || colour != 0 || shadows != 0 ||
            vibrance != 0 || vignette != 0 || (cube != nil && mix > 0)
    }

    func image(_ input: CIImage, still: Bool) -> CIImage {
        var working = input
        if transforms {
            switch turns % 4 {
            case 1: working = working.oriented(.right)
            case 2: working = working.oriented(.down)
            case 3: working = working.oriented(.left)
            default: break
            }
            if mirror { working = working.oriented(.upMirrored) }
            let b = working.extent
            let size = outputSize(input.extent.size, video: !still)
            let x = ((b.width - size.width) * CGFloat(1 + offset) / 2).rounded()
            let y = ((b.height - size.height) * CGFloat(1 - offset) / 2).rounded()
            let rect = CGRect(origin: CGPoint(x: b.minX + x, y: b.minY + y), size: size)
            working = working.cropped(to: rect)
        }
        working = working.transformed(by: CGAffineTransform(translationX: -working.extent.minX, y: -working.extent.minY))
        if light != 0 { working = working.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: light]) }
        if warmth != 0 {
            working = working.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500 - CGFloat(warmth) * 1450, y: 0),
                "inputTargetNeutral": CIVector(x: 6500, y: 0)
            ])
        }
        if highlights > 0 || shadows != 0 {
            working = working.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 0.25, y: 0.25 + 0.13 * shadows),
                "inputPoint2": CIVector(x: 0.5, y: 0.5 - 0.025 * highlights),
                "inputPoint3": CIVector(x: 0.75, y: 0.75 - 0.09 * highlights),
                "inputPoint4": CIVector(x: 1, y: 1 - 0.17 * highlights)
            ])
        }
        if contrast != 0 || colour != 0 {
            working = working.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1 + contrast * 0.38, kCIInputSaturationKey: 1 + colour
            ])
        }
        if vibrance != 0 {
            working = working.applyingFilter("CIVibrance", parameters: ["inputAmount": vibrance])
        }
        if vignette > 0 {
            working = working.applyingFilter("CIVignette", parameters: [
                kCIInputIntensityKey: 1.6 * vignette, kCIInputRadiusKey: 1.5
            ])
        }
        working = film.render(working, amount: intensity)
        if let cube { working = cube.apply(to: working, amount: mix) }
        return working
    }
}

enum EditError: LocalizedError {
    case load, export, audio, photo, storage
    var errorDescription: String? {
        switch self {
        case .load: return "Couldn’t load the original. Check iCloud and Photos access."
        case .export: return "Couldn’t export this clip. The original is safe."
        case .audio: return "Sound was missing from the export. No copy saved."
        case .photo: return "Couldn’t render this image. The original is safe."
        case .storage: return "Couldn’t save the copy. Check storage and Photos access."
        }
    }
}

struct VideoCut {
    var start: Double
    var end: Double
    var silent: Bool
    var range: CMTimeRange {
        CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60000),
                    end: CMTime(seconds: end, preferredTimescale: 60000))
    }
}

enum EditRender {
    static let context = CIContext(options: [.cacheIntermediates: false])
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    static func thumbnail(_ data: Data) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1500,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }

    static func preview(_ source: CGImage, grade: EditGrade) -> CGImage? {
        let output = grade.image(CIImage(cgImage: source), still: true)
        return context.createCGImage(output, from: output.extent)
    }

    static func photo(_ data: Data, grade: EditGrade, output: URL) throws {
        guard let source = CIImage(data: data, options: [.applyOrientationProperty: true]) else { throw EditError.photo }
        let rendered = grade.image(source, still: true)
        guard !rendered.extent.isEmpty else { throw EditError.photo }
        // Flatten the orientation and discard the original EXIF orientation and GPS.
        try context.writeJPEGRepresentation(of: rendered.settingProperties([:]), to: output, colorSpace: space,
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.97])
    }

    static func composition(asset: AVAsset, grade: EditGrade, frameTime: CMTime) -> AVVideoComposition? {
        guard grade.needsColour || grade.transforms else { return nil }
        let base = AVVideoComposition(asset: asset, applyingCIFiltersWithHandler: { request in
            autoreleasepool {
                let source = request.sourceImage
                let result = grade.image(source, still: false)
                request.finish(with: result, context: context)
            }
        })
        // The CI convenience composition chooses a default cadence. Retain the
        // source frame interval (including 59.94) for normal-speed CamPro takes.
        guard let mutable = base.mutableCopy() as? AVMutableVideoComposition else { return nil }
        if grade.transforms { mutable.renderSize = grade.outputSize(base.renderSize, video: true) }
        if frameTime.isNumeric, frameTime.seconds >= 1.0/240, frameTime.seconds <= 1 {
            mutable.frameDuration = frameTime
        }
        return mutable
    }

    static func frame(_ asset: AVAsset, at seconds: Double, grade: EditGrade, output: URL) async throws {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let result = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 120000))
        try Task.checkCancellation()
        let image = grade.image(CIImage(cgImage: result.image), still: false)
        try context.writeJPEGRepresentation(of: image.settingProperties([:]), to: output, colorSpace: space,
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.97])
    }

    static func previewComposition(_ asset: AVAsset, grade: EditGrade, frameTime: CMTime) async -> AVVideoComposition? {
        guard !Task.isCancelled else { return nil }
        return composition(asset: asset, grade: grade, frameTime: frameTime)
    }

    static func video(asset: AVAsset, mix: AVAudioMix?, grade: EditGrade, cut: VideoCut,
                      frameTime: CMTime, output: URL, progress: @escaping (Float) -> Void) async throws {
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let source: AVAsset
        if cut.silent, !audio.isEmpty {
            // Remove the audio track, including its samples, from muted shares.
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditError.load }
            let silent = AVMutableComposition()
            guard let video = silent.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw EditError.export }
            let span = try await track.load(.timeRange)
            try video.insertTimeRange(span, of: track, at: span.start)
            video.preferredTransform = try await track.load(.preferredTransform)
            source = silent
        } else { source = asset }
        guard let encoder = AVAssetExportSession(asset: source, presetName: AVAssetExportPresetHighestQuality)
        else { throw EditError.export }
        if !cut.silent { encoder.audioMix = mix }
        let composition = composition(asset: source, grade: grade, frameTime: frameTime)
        if (grade.needsColour || grade.transforms) && composition == nil { throw EditError.export }
        encoder.videoComposition = composition
        encoder.outputURL = output
        encoder.outputFileType = .mov
        encoder.timeRange = cut.range
        let reports = Task {
            while !Task.isCancelled {
                progress(encoder.progress)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            if encoder.status == .exporting || encoder.status == .waiting { encoder.cancelExport() }
        }
        defer { reports.cancel() }
        try Task.checkCancellation()
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                encoder.exportAsynchronously { continuation.resume() }
            }
        }, onCancel: { reports.cancel() })
        try Task.checkCancellation()
        guard encoder.status == .completed else { throw EditError.export }
        let file = AVURLAsset(url: output)
        let pictures = try await file.loadTracks(withMediaType: .video)
        let sound = try await file.loadTracks(withMediaType: .audio)
        let time = try await file.load(.duration)
        guard !pictures.isEmpty, abs(time.seconds - (cut.end - cut.start)) < 0.25 else { throw EditError.export }
        if let expected = composition?.renderSize, let track = pictures.first {
            let size = try await track.load(.naturalSize)
            if abs(size.width - expected.width) > 1 || abs(size.height - expected.height) > 1 { throw EditError.export }
        }
        guard cut.silent ? sound.isEmpty : (audio.isEmpty || !sound.isEmpty) else { throw EditError.audio }
    }

    static func save(_ url: URL, video: Bool) async throws {
        var identifier: String?
        let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard permission == .authorized || permission == .limited else { throw EditError.storage }
        try Task.checkCancellation()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            identifier = request.placeholderForCreatedAsset?.localIdentifier
            request.addResource(with: video ? .video : .photo, fileURL: url, options: nil)
        }
        if let identifier { ShotIndex.add(identifier) }
    }
}
