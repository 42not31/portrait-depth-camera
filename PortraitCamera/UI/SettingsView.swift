
import SwiftUI

struct SettingsView: View {
    @ObservedObject var camera: CameraModel
    @ObservedObject var settings: CamProSettings
    @AppStorage("economicalPreview") private var economical = false
    @AppStorage("camproHaptics") private var haptics = true
    @AppStorage("finderQuality") private var quality: FinderQuality = .balanced
    @AppStorage("cameraMinimal") private var minimal = true
    @Environment(\.dismiss) private var dismiss

    private var version: String {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return "\(version)  (\(build))"
    }

    private func option(_ title: String, _ symbol: String, _ binding: Binding<Bool>) -> some View {
        Toggle(isOn: binding) { Label(title, systemImage: symbol) }.cameraTick(binding.wrappedValue)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Preview quality", selection: $quality) {
                        ForEach(FinderQuality.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .cameraTick(quality)
                    option("Low power preview", "battery.75percent", $economical)
                } header: {
                    Text("Viewfinder quality")
                } footer: {
                    Text(economical ? "Low power limits the effects preview to 448 pixels and 15 fps. Saved resolution stays the same." : quality.explanation + " This affects live effects only. Depth blur is applied on capture.")
                }
                Section("Viewfinder") {
                    option("Control haptics", "hand.tap", $haptics)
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
                    option("Keep unedited original", "photo.on.rectangle", $camera.keepOriginal)
                    option("Reduce low-light noise", "moon.stars", $camera.lowLight)
                    option("Prioritize photo quality", "camera.aperture", $camera.preferQuality)
                    option("Editable Live Photo styles", "livephoto", $camera.styleLiveMotion)
                        .disabled(!camera.tests.allows(.editable))
                    if !camera.tests.allows(.editable) {
                        Text("Editable Styles are disabled in Advanced.").font(.footnote)
                    }
                } header: {
                    Text("Capture")
                } footer: {
                    Text("Keep unedited original saves a second, full-frame photo when CamPro processes a still. RAW and Live Photos are excluded. Live uses 1× at 4:3 and restores your style and crop when turned off.")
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
                Section {
                    NavigationLink {
                        AdvancedCameraSettings(camera: camera)
                    } label: {
                        HStack {
                            Label("Advanced", systemImage: "slider.horizontal.3")
                            Spacer()
                            if !camera.tests.disabled.isEmpty {
                                Text(camera.tests.paused ? "Paused" : "\(camera.tests.disabled.count) off")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text("Test individual effects, camera aids and export options.")
                }
                Section("Shooting tips") {
                    DisclosureGroup("Photo & Portrait") {
                        Text("Press and hold to lock focus and exposure where supported. Tap again to release. In Portrait, use the aperture icon to set lighting and blur on capture.")
                        Text("For an unblurred portrait that retains available depth, choose Natural light and turn blur off.")
                    }
                    DisclosureGroup("Video") {
                        Text("Tap the frame and speed control to choose a crop and frame rate. The finder and recording use the same pixels.")
                        Text("Choose 60 fps for smooth video. Slow motion records a clean full frame at 60, 120 or 240 fps when available, then slows picture and sound to 30 fps playback.")
                        Text("The microphone meter confirms input. If there is no signal, tap the mic to reconnect. In LiveContainer, check Settings → Privacy & Security → Microphone for the host app.")
                        Text("At 30 fps or below, Cinematic uses system depth when available. People uses subject separation for people only. Both effects are rendered into the saved clip.")
                        Text("Tap to focus. Hold to set a distance on supported cameras. Double-tap to track in Cinematic. Turn on focus marks and tap two positions, then switch between A and B during a take.")
                        Text("Open Gallery to review, trim, grade and share your latest clip. Editing saves a separate copy.")
                    }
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

private struct AdvancedCameraSettings: View {
    @ObservedObject var camera: CameraModel
    @State private var confirmReset = false

    private func stage(_ key: CameraStage, _ label: String) -> some View {
        Toggle(label, isOn: Binding(
            get: { !camera.tests.disabled.contains(key) },
            set: { enabled in
                var next = camera.tests
                if enabled { next.disabled.remove(key) } else { next.disabled.insert(key) }
                if next.disabled.isEmpty { next.paused = false }
                camera.tests = next
            }
        ))
        .disabled(camera.tests.paused)
    }

    private var overview: some View {
        Section {
            Toggle("Pause overrides", isOn: $camera.tests.paused)
                .disabled(camera.tests.disabled.isEmpty)
            Button("Test without live effects") {
                var next = camera.tests
                next.paused = false
                next.disabled.formUnion([.stylePreview, .lensPreview, .peaking, .redraw])
                camera.tests = next
            }
            Button("Test without face analysis") {
                var next = camera.tests
                next.paused = false
                next.disabled.formUnion([.eyeTracking, .analysis])
                camera.tests = next
            }
            Button("Restore all switches") { confirmReset = true }
                .disabled(camera.tests.disabled.isEmpty)
        } header: {
            Text(camera.tests.paused ? "Paused" : "\(camera.tests.disabled.count) switched off")
        } footer: {
            Text("On lets your usual settings apply. Off skips that step across launches. Test buttons add to your current overrides. Pause to compare with your usual camera. Your presets stay intact.")
        }
    }

    var body: some View {
        List {
            overview
            Section {
                stage(.stylePreview, "Style preview")
                stage(.lensPreview, "Cinema preview")
                stage(.redraw, "Extra Portrait frames while editing")
                stage(.eyeTracking, "Eye autofocus")
                stage(.analysis, "Face warnings")
                stage(.histogram, "Histogram and clipping alerts")
                stage(.peaking, "Focus peaking")
            } header: {
                Text("Viewfinder and focus")
            } footer: {
                Text("Preview switches leave saved effects on. Turning off eye focus can change where the camera focuses.")
            }
            Section {
                stage(.fastShader, "Fast rendering in Smooth")
                stage(.nativeFPS, "Preview above 15 fps")
            } header: {
                Text("Performance")
            } footer: {
                Text("Turn off fast rendering to compare Smooth with the full colour processing at the same preview size. The frame limit applies to effects only. Heat and power limits always take priority.")
            }
            Section("Styles · Preview and photo") {
                stage(.tone, "Tone")
                stage(.colour, "Warmth")
                stage(.palette, "Palette and monochrome")
                stage(.highlights, "Highlight adjustment")
                stage(.vibrance, "Vibrance")
                stage(.lut, "Custom LUT")
                stage(.texture, "Soft, Glow and Film")
                stage(.grain, "Film grain")
            }
            Section {
                stage(.lens, "Cinema rendering")
                stage(.streaks, "Anamorphic blue flares")
            } header: {
                Text("Lenses · Preview and photo")
            } footer: {
                Text("Cinema off skips lens effects and flares. The selected framing and camera stay in place. Portrait can still add its own blur.")
            }
            Section {
                stage(.depthBlur, "Apply depth blur")
                stage(.denoise, "Low-light noise reduction")
                stage(.editable, "Add editable Styles for Photos")
            } header: {
                Text("Saved photos")
            } footer: {
                Text("Skipping blur keeps available depth data. Skipping editable Styles bypasses CamPro’s Photos compatibility step for stills and Live Photos. Colour edits can still be permanent.")
            }
            Section("Controls and feedback") {
                stage(.pinch, "Pinch to zoom")
                stage(.tapFocus, "Tap to focus and expose")
                stage(.shutterFlash, "Shutter animation")
                stage(.shutterHaptic, "Shutter vibration")
                stage(.motion, "Camera animations")
            }
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
        .toggleStyle(SwitchToggleStyle(tint: Color(white: 0.53)))
        .confirmationDialog("Restore all Advanced switches?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Restore switches") { camera.tests = CameraTests() }
            Button("Cancel", role: .cancel) {}
        }
    }
}
