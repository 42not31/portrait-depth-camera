import AVFoundation
import SwiftUI

enum CaptureMode: String, CaseIterable, Identifiable {
    case photo
    case portrait

    var id: String { rawValue }

    var title: String {
        switch self {
        case .photo: return "PHOTO"
        case .portrait: return "PORTRAIT"
        }
    }
}

enum PhotoLens: String, CaseIterable, Identifiable {
    case ultraWide
    case wide

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ultraWide: return "0.5×"
        case .wide: return "1×"
        }
    }

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide: return .builtInUltraWideCamera
        case .wide: return .builtInWideAngleCamera
        }
    }
}

enum PhotoFlashMode: String, CaseIterable, Identifiable {
    case off
    case auto
    case on

    var id: String { rawValue }

    var title: String { rawValue.uppercased() }

    var captureMode: AVCaptureDevice.FlashMode {
        switch self {
        case .off: return .off
        case .auto: return .auto
        case .on: return .on
        }
    }
}

enum PhotoAspectRatio: String, CaseIterable, Identifiable {
    case fourThree
    case sixteenNine
    case scope

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fourThree: return "4:3"
        case .sixteenNine: return "9:16"
        case .scope: return "2.39:1"
        }
    }

    var value: CGFloat {
        switch self {
        case .fourThree: return 4.0 / 3.0
        // The sensor image is landscape before its EXIF orientation is applied.
        // A 16:9 raw crop displays upright as 9:16 for portrait-oriented captures.
        case .sixteenNine: return 16.0 / 9.0
        case .scope: return 2.39
        }
    }
}

enum FinderQuality: String, CaseIterable, Identifiable {
    case smooth = "Smooth"
    case balanced = "Balanced"
    case detail = "Detail"

    var id: Self { self }

    func pixels(portrait: Bool) -> CGFloat {
        switch self {
        case .smooth: return portrait ? 512 : 640
        case .balanced: return portrait ? 640 : 768
        case .detail: return portrait ? 896 : 1080
        }
    }

    var explanation: String {
        switch self {
        case .smooth: return "Uses a lighter approximation of effects for faster framing."
        case .balanced: return "Uses the photo filters at a moderate preview resolution."
        case .detail: return "Uses the photo filters at higher resolution. Uses more power."
        }
    }
}

enum MenuDisplayStyle: String, CaseIterable, Identifiable {
    case iconsAndText
    case iconsOnly

    var id: String { rawValue }
    var title: String {
        switch self {
        case .iconsAndText: return "Icons + Name"
        case .iconsOnly: return "Icons Only"
        }
    }
}

enum CamProTheme {
    static var accent: Color {
        .white
    }
    static var accentMuted: Color { accent.opacity(0.18) }
}

final class CamProSettings: ObservableObject {
    @Published var mirrorFrontCamera: Bool {
        didSet { defaults.set(mirrorFrontCamera, forKey: Keys.mirrorFrontCamera) }
    }
    @Published var showGrid: Bool {
        didSet { defaults.set(showGrid, forKey: Keys.showGrid) }
    }
    @Published var showFocusReticle: Bool {
        didSet { defaults.set(showFocusReticle, forKey: Keys.showFocusReticle) }
    }
    @Published var keepScreenAwake: Bool {
        didSet { defaults.set(keepScreenAwake, forKey: Keys.keepScreenAwake) }
    }
    @Published var menuDisplayStyle: MenuDisplayStyle {
        didSet { defaults.set(menuDisplayStyle.rawValue, forKey: Keys.menuDisplayStyle) }
    }
    @Published var includeApplePhotoMetadata: Bool {
        didSet { defaults.set(includeApplePhotoMetadata, forKey: Keys.includeApplePhotoMetadata) }
    }
    @Published var includeSemanticMattes: Bool {
        didSet { defaults.set(includeSemanticMattes, forKey: Keys.includeSemanticMattes) }
    }
    @Published var includeDepthData: Bool {
        didSet { defaults.set(includeDepthData, forKey: Keys.includeDepthData) }
    }
    @Published var includePortraitMatte: Bool {
        didSet { defaults.set(includePortraitMatte, forKey: Keys.includePortraitMatte) }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.mirrorFrontCamera = defaults.object(forKey: Keys.mirrorFrontCamera) as? Bool ?? true
        self.showGrid = defaults.object(forKey: Keys.showGrid) as? Bool ?? false
        self.showFocusReticle = defaults.object(forKey: Keys.showFocusReticle) as? Bool ?? true
        self.keepScreenAwake = defaults.object(forKey: Keys.keepScreenAwake) as? Bool ?? true
        self.menuDisplayStyle = MenuDisplayStyle(
            rawValue: defaults.string(forKey: Keys.menuDisplayStyle) ?? MenuDisplayStyle.iconsAndText.rawValue
        ) ?? .iconsAndText
        self.includeApplePhotoMetadata = defaults.object(forKey: Keys.includeApplePhotoMetadata) as? Bool ?? true
        self.includeSemanticMattes = defaults.object(forKey: Keys.includeSemanticMattes) as? Bool ?? true
        self.includeDepthData = defaults.object(forKey: Keys.includeDepthData) as? Bool ?? true
        self.includePortraitMatte = defaults.object(forKey: Keys.includePortraitMatte) as? Bool ?? true
    }

    private enum Keys {
        static let mirrorFrontCamera = "campro.mirrorFrontCamera"
        static let showGrid = "campro.showGrid"
        static let showFocusReticle = "campro.showFocusReticle"
        static let keepScreenAwake = "campro.keepScreenAwake"
        static let menuDisplayStyle = "campro.menuDisplayStyle"
        static let includeApplePhotoMetadata = "campro.includeApplePhotoMetadata"
        static let includeSemanticMattes = "campro.includeSemanticMattes"
        static let includeDepthData = "campro.includeDepthData"
        static let includePortraitMatte = "campro.includePortraitMatte"
    }
}
