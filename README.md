# CamPro 3.0

A SwiftUI camera for iPhone with Photo, Portrait and Video in the same viewfinder. Main test device is iPhone 13. The deployment target is iOS 17. Camera capabilities are checked at runtime.

## Shoot a sequence

- **Expansive landscape** — Rotate the phone, select Video, then tap the frame and speed control. Try Large format 1.43, 24 fps when available, Prime at low strength and Daylight film. Use Depth off to retain detail at a distance.
- **Dialogue** — Use Wide 1.90 and Natural depth. In the ellipsis menu, lock white balance under stable lighting and enable focus marks. Tap the two positions in the shot, then switch between A and B during the take. Marks remember positions. Tap to focus again if a subject moves. In Cinematic, double-tap a subject to request tracking.
- **Night street** — Try Scope 2.39, Anamorphic, highlight flares and Tungsten. Isolated lamps produce a stronger response than broad bright surfaces. Use the Light dial to protect highlights. Leave depth off in very low light.
- **Short vertical clip** — Hold the phone upright for 9:16 and enable the grid. Tap play after saving to review or share the last take before leaving Video. The saved copy stays in Photos.

### Recording details

The camera requests HD capture with a 720p fallback. Framing crops the same image for the finder and the H.264 movie. Full, Large format, Wide and Scope change the frame shape. Digital framing cannot increase the sensor size or field of view. Available 24, 25 and 30 fps choices depend on the active format. The frame menu shows the encoded dimensions. Dropped frames remain possible under load.

Cinematic requests system depth on compatible configurations from iOS 26. People is the fallback using subject segmentation. Both render depth into the movie. Background blur cannot be adjusted in Photos after recording. The depth setting, lens, print, frame and orientation are fixed during a take. Exposure and focus remain accessible. Silent recording is supported. A movie that fails to save stays in app storage for retry.

## Photo and Portrait

- Hold a point to lock available autofocus and exposure. Tap to release. Open the controls next to the shutter for focus, ISO, exposure, crops and lenses.
- In Portrait, the aperture button controls subject lighting and blur applied on save. Natural light with blur off keeps available depth without rendering additional blur. Soft fill lifts the subject. Studio and Low key also darken the background.
- Keep unedited original is optional. A processed still gets a second uncropped camera file. Live Photos and RAW pairs use separate capture paths. Live temporarily suspends the current style and crop.
- Photo styles and LUTs are rendered into the saved image. Optional Photos style compatibility uses the pinned Shalielie source and bundled profiles. Photos support varies by file and OS. Test before committing to a workflow.

## Build and release

Clone recursively, or run git submodule update --init --recursive. Open PortraitCamera.xcodeproj in Xcode with the iOS 26 SDK or newer and Metal tools. GitHub Actions and Codemagic generate an unsigned iPhone IPA. Sign for the intended device before installation. Bundle ID is com.abhi.portraitdepth.

Before distributing, configure an Apple team, signing and provisioning for the release archive. Verify the privacy manifest and actual data flows, provide privacy and support URLs, review compatibility of style metadata and redistribution rights for profile resources, and run archive validation. The third-party MIT notice is included in the bundle.

### Physical-device checks before release

1. Test camera denial, Photos add-only denial and microphone denial separately. Verify silent capture and retry. Verify the last clip plays with sound, shares and returns to the finder.
2. Record with both cameras at every offered speed and crop in portrait and both landscape orientations. Compare saved framing, focus position, clip duration, audio sync and motion against the finder. Switch modes rapidly and test an interruption and a background transition.
3. Exercise native depth, People and Off. Check moving hair, dark scenes, a stationary background without people, switching between A and B, and flicker under indoor lights. Test a long take while watching heat, storage, dropped frames and memory.
4. Verify RAW pairing, Live motion and return to the previous crop, the optional original, portrait lighting, and available depth in Photos. Test front-camera mirroring, manual controls, VoiceOver, Reduce Motion and the shortest landscape height.
