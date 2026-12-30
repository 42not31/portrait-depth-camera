# CamPro 3.3

A SwiftUI camera for iPhone with Photo, Portrait and Video in the same viewfinder. Main test device is iPhone 13. The deployment target is iOS 17. Camera capabilities are checked at runtime.

## Build 74 · Gallery and editor

- Open the gallery from any camera mode. Change the grid size, or hold a thumbnail to add it to Picks. Picks stay in CamPro on this device. The latest take has a temporary shortcut across mode switches. For older captures, grant Photos read access.
- Tap Edit on a clip. Select In or Out, drag the thumbnail strip, then use the frame buttons for precise adjustments. Play previews the selection. Save frame creates a JPEG of the current position with your edits. Mute removes audio from the exported copy.
- Both editors offer film, saved and imported .cube LUTs, tonal adjustments, crop position, rotation and mirroring. Open the ellipsis menu for undo, redo and reset. Hold a photo to compare it with the original.
- Save copy creates a JPEG or MOV in Photos. Keep the source for RAW, Live Photo, portrait depth, HDR or cinematic refocusing data. Edits are rendered into the copy.
- The haptics switch controls CamPro feedback. Feedback pauses during movie recording.

### Device checks

Record a portrait clip with speech, switch to Photo, open the last take, trim both ends and save a frame. Export a rotated 16:9 copy with sound, then a muted 9:16 copy. Check both in Photos for orientation, framing and audio. Verify the original is unchanged. Repeat with a landscape clip and a still. Test limited Photos access and cancellation during export.

## Recording fixes

- Video keeps the selected resolution and rate during microphone recovery. If the camera cannot start, use **Format** to change the selection or **Use HD 30** where supported.
- The mic menu can reconnect or try the iPhone microphone while keeping the viewfinder open. In LiveContainer the host still needs microphone permission. CamPro requires a signal before starting a sound take. Choose **Mute microphone** for silent shooting.
- Open **Video → … → Video diagnostics** for the requested format, camera and delivered rates, last take and file details, audio route and last camera issue. Wait a second after switching speeds for the input estimate. A slow clip can show 120 fps captured and 30 fps in the finished file. Copy details only if you want to share them.
- Portrait style changes skip duplicate redraws. Switching camera inputs refreshes orientation and mirroring. The still and video previews skip stale work under load.

### Checking a test clip

Use the original MOV. For example, check a short 4K60 clip with speech using `python3 Tests/verify_movie.py take.mov --fps 60 --size 3840 2160`. For a five-second 120 fps take exported at quarter speed, use `--fps 30 --duration 20`. Add `--muted` only for intentionally silent clips. The script needs FFmpeg and ffprobe on the computer. It checks track boundaries and signal, not lip sync or microphone quality.

## Build 73

- **4K clean.** In Video open the speed menu → 4K · Clean. Choose an available rate up to 60 fps. Full-frame HEVC passes through without cropping, live colour or synthetic blur. Focus and exposure still work where supported. Use Gallery to add colour later. The finder is capped at 30 fps in this mode. Select an HD rate to restore the look controls and depth.
- **Motion and exposure.** Under Light, choose Shutter on the wide camera. Try 180° for natural motion or 90° for crisper frames. At 24 fps they request 1/48 or 1/96 second. 1/50 and 1/100 are available for compatible frame rates and formats. CamPro starts from the metered ISO, then holds it. Adjust ISO with the dial. Strong daylight may require an ND filter. Choose Auto to resume metering.
- **Pull focus.** Choose Video → 60 fps on the rear wide camera, then Looks → Focus. Hold the current distance and adjust the dial. The magnifier shows 2× centre detail before recording and leaves saved framing unchanged. Set A, repeat for B, and choose a duration from 0.6 to 5 seconds. Tap A or B to move the lens. The Focus button stays available during recording. The control uses device lens positions, so the scale is relative. Rates depend on motor response. Auto resumes autofocus. Switching cameras or starting a new session resets the marks.
- **Follow a subject.** Double-tap a distinct object at 60 fps or below on a focusing camera. Regular video follows the subject with Vision. A moving white frame shows where CamPro is looking. Tap once for ordinary autofocus. Cinematic uses system tracking. On fixed-focus cameras the optical controls are hidden. The separate tap marks in the menu are positions on the frame.
- **Lock the light.** Under Light, use AE to hold exposure and WB to hold colour where available. Release AE to change exposure compensation. Watch for the microphone bars before a take.
- **Gallery.** Open the lower-left button in any mode. Viewing the grid is optional. Grant selected or full Photos access when prompted. CamPro remembers up to 3,000 local asset IDs from this version forward. Choose Recents to find older images or clips. The grid loads small thumbnails and fetches cloud originals on selection. Video also offers the latest local take without library browsing access.
- **Edit.** Pick a shot and tap Edit. Film, exposure, contrast, highlights, colour and warmth are shared. Rotate or centre-crop photos and hold to compare. For video, set In and Out, play the selection, and optionally remove audio. Save copy writes a new JPEG or MOV. The original retains its data. Live motion, RAW, depth and editable style metadata stay with the source. Copies are flattened, and exports may change codec or colour range.
- **Stills.** Balanced portrait blur, cleaner foreground edges, preference for tapped depth, less denoising on highlights and stronger protection against late eye-focus events.

## Video speeds and audio

- **Speed** — Open the frame and speed menu. Video offers 24, 25, 30, 50 and 60 fps where supported. Selecting a speed changes the camera format. The finder shows the requested frame rate. Diagnostics report measured delivery separately. A saved preference takes priority over the 60 fps default.
- **Slow motion** — Choose 2× at 60 fps, 4× at 120 fps or 8× at 240 fps when offered. Shoot in bright light. Slow motion uses the full uncropped video frame and temporarily suspends grading and synthetic depth. Capture uses camera buffers directly. The app retimes sound and picture together for 30 fps playback. Sound will be lower in pitch. Allow extra time and storage for export. An export failure keeps the original high-speed take.
- **Audio** — Wait for the input meter. If it stays off, tap the mic to reconnect. Check Settings → Privacy & Security → Microphone for CamPro or the copy of LiveContainer that launches it. Close other recorders or disconnect a headset and retry. Capture without audio requires explicitly choosing Mute microphone.
- **Focus** — Tap to refocus. Hold for a fixed distance where available. Tap again to release. The regular camera uses smooth autofocus where available. Cinematic supports double-tap tracking. Depth is reserved for 30 fps or below. At higher rates use the depth button to switch back.
- **Film** — The same adjustable Daylight, Tungsten, Amber, Coast and Silver profiles are in Styles → Film for stills and Looks → Film for normal-speed video. A selected video print replaces the inherited photo print. Other enabled style adjustments carry over.

## Shoot a sequence

- **Expansive landscape** — Rotate the phone, select Video, then tap the frame and speed control. Try Large format 1.43, 24 fps when available, Prime at low strength and Daylight film. Use Depth off to retain detail at a distance.
- **Dialogue** — Use Wide 1.90 and Natural depth. In the ellipsis menu, lock white balance under stable lighting and enable focus marks. Tap the two positions in the shot, then switch between A and B during the take. Marks remember positions. Tap to focus again if a subject moves. In Cinematic, double-tap a subject to request tracking.
- **Night street** — Try Scope 2.39, Anamorphic, highlight flares and Tungsten. Isolated lamps produce a stronger response than broad bright surfaces. Use the Light dial to protect highlights. Leave depth off in very low light.
- **Short vertical clip** — Hold the phone upright for 9:16 and enable the grid. Open Gallery → Review last take to watch or share before leaving Video. The saved copy stays in Photos.

### Recording details

The default is HD with a 720p fallback. 4K clean is opt-in on compatible cameras. Framing crops the same image for the finder and the H.264 movie. Full, Large format, Wide and Scope change the frame shape. Digital framing cannot increase the sensor size or field of view. The frame menu shows the encoded dimensions. Dropped frames remain possible under load.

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

1. Check 4K options and file dimensions in landscape and portrait, including 60 fps where available. Change ISO at 180°, resume automatic exposure and switch to Photo. On a supported camera, set two physical marks with different subjects and check pulls in both directions. Tap during a pull and verify autofocus takes over. Track a person across the frame and out of view. Repeat after rotating, changing frame rate and leaving Cinematic. Verify AE and WB reset on exit.
2. Check the gallery with add-only, limited, full and denied access. Trim a portrait and a landscape clip with and without sound. Verify orientation, duration and audio in Photos. Compare a cropped photo with its original. Check iCloud downloads, interrupted exports and returning to capture.
3. Confirm a normal clip played in Photos has audible speech, then repeat inside LiveContainer. Check meter activity, disconnect a headset, and deny then restore mic permission. Test camera denial, Photos add-only denial and microphone denial separately. Verify silent capture and retry. Verify the last clip plays with sound, shares and returns to the finder.
4. Record with both cameras at every offered speed and crop in portrait and both landscape orientations. Compare saved framing, focus position, clip duration, audio sync and motion against the finder. Switch modes rapidly and test an interruption and a background transition.
5. Check a five-second take at each supported slow speed. Expect about 10, 20 and 40 seconds of playback respectively. Verify audio and motion stay aligned. Exercise native depth, People and Off. Check moving hair, dark scenes, a stationary background without people, switching between A and B, and flicker under indoor lights. Test a long take while watching heat, storage, dropped frames and memory.
6. Verify RAW pairing, Live motion and return to the previous crop, the optional original, portrait lighting, and available depth in Photos. Test front-camera mirroring, manual controls, VoiceOver, Reduce Motion and the shortest landscape height.
