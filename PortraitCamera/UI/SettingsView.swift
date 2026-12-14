
import SwiftUI

struct SettingsView: View {
    @ObservedObject var camera: CameraModel
    @ObservedObject var settings: CamProSettings
    @AppStorage("economicalPreview") private var economical = false
    @AppStorage("finderQuality") private var quality: FinderQuality = .balanced
    @AppStorage("cameraMinimal") private var minimal = false
    @Environment(\.dismiss) private var dismiss

    private var version: String {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return "\(version)  (\(build))"
    }

    private func option(_ title: String, _ symbol: String, _ binding: Binding<Bool>) -> some View {
        Toggle(isOn: binding) { Label(title, systemImage: symbol) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Preview quality", selection: $quality) {
                        ForEach(FinderQuality.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .sensoryFeedback(.selection, trigger: quality)
                    option("Low power preview", "battery.75percent", $economical)
                } header: {
                    Text("Viewfinder quality")
                } footer: {
                    Text(economical ? "Low power limits the effects preview to 448 pixels and 15 fps. Saved resolution stays the same." : quality.explanation + " This affects live effects only. Depth blur is applied on capture.")
                }
                Section("Viewfinder") {
                    option("Minimal controls", "viewfinder", $minimal)
                    Picker(selection: $settings.menuDisplayStyle) {
                        ForEach(MenuDisplayStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    } label: { Label("Control labels", systemImage: "circle.grid.3x3") }
                    option("Grid", "grid", $settings.showGrid)
                    option("Focus reticle", "scope", $settings.showFocusReticle)
                    option("Keep screen awake", "sun.max", $settings.keepScreenAwake)
                }
                Section {
                    option("Mirror selfies", "arrow.left.and.right.righttriangle.left.righttriangle.right", $settings.mirrorFrontCamera)
                    option("Reduce low-light noise", "moon.stars", $camera.lowLight)
                    option("Prioritize photo quality", "camera.aperture", $camera.preferQuality)
                    option("Editable Live Photo styles", "livephoto", $camera.styleLiveMotion)
                } header: {
                    Text("Capture")
                } footer: {
                    Text("Live Photos use 1× at 4:3 and reset the current look. Editable styles take longer to save.")
                }
                Section {
                    option("Apple metadata", "info.circle", $settings.includeApplePhotoMetadata)
                    option("Depth data", "square.3.layers.3d", $settings.includeDepthData)
                    option("Portrait matte", "person.crop.square", $settings.includePortraitMatte)
                    option("Semantic mattes", "square.on.square.dashed", $settings.includeSemanticMattes)
                } header: {
                    Text("Photo data")
                } footer: {
                    Text("Depth data lets Cinema separate the subject from the background on supported cameras.")
                }
                Section("About") {
                    LabeledContent("CamPro", value: version)
                    LabeledContent("Developer", value: "Abhijeet Mitra")
                }
            }
            .listStyle(.insetGrouped)
            .toggleStyle(SwitchToggleStyle(tint: Color(white: 0.53)))
            .scrollContentBackground(.hidden)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "checkmark").fontWeight(.semibold)
                    }.accessibilityLabel("Done")
                }
            }
            .onAppear {
                camera.includeApplePhotoMetadata = settings.includeApplePhotoMetadata
                camera.includeSemanticMattes = settings.includeSemanticMattes
                camera.includeDepthData = settings.includeDepthData
                camera.includePortraitMatte = settings.includePortraitMatte
            }
            .onChange(of: settings.includeApplePhotoMetadata) { camera.includeApplePhotoMetadata = $0 }
            .onChange(of: settings.includeSemanticMattes) { camera.includeSemanticMattes = $0 }
            .onChange(of: settings.includeDepthData) { camera.includeDepthData = $0 }
            .onChange(of: settings.includePortraitMatte) { camera.includePortraitMatte = $0 }
        }
        .tint(Color.white)
        .preferredColorScheme(.dark)
    }
}

// References:
// Apple AVDepthData: https://developer.apple.com/documentation/avfoundation/avdepthdata
// Apple AVSemanticSegmentationMatte: https://developer.apple.com/documentation/avfoundation/avsemanticsegmentationmatte
// Apple portrait effects matte: https://developer.apple.com/documentation/avfoundation/avportraiteffectsmatte
