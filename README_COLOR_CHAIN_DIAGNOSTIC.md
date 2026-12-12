# HUD Controller v90.35.3.24.50 — Live Map Color / H.264 Reference-Chain Diagnostic Build

## User workflow (do not interact with the phone while driving)
1. Install through the existing iOS 27 GitHub Actions workflow and TestFlight.
2. Before driving, while parked, select the normal map/filter preset, open Navigation → Custom Map Mode → Live Map Color Diagnosis, and tap **Capture Normal Reference**.
3. Drive normally. If the map becomes blue/purple/magenta or contrast/saturation changes, pull over safely. **Do not switch to the CarPlay home screen**, do not change the filter, and do not restart the app before capturing the failure.
4. Tap **Mark Color Issue**. It saves a lossless decoded map PNG, the last sent HUD JPEG, a newly rendered HUD JPEG, decoder/frame counter and filter settings; it reserves an independent 8 MiB raw H.264 pre-event + 8 MiB post-event capture. This **never resets** the decoder or the CarPlay source.
5. Keep Map Mode running for roughly 30 seconds or until the color persists, then tap **Collect Diagnostic ZIP** (while parked) and **Share Diagnostic ZIP**. Attach that ZIP to the chat together with the time the fault appeared.
6. If the map recovers after switching CarPlay away/back, do that only *after* the evidence has been marked. Optionally tap Capture Normal Reference again to compare recovery.

## Evidence inside ZIP
- `timeline.jsonl`: bounded periodic (~6 s) `COLOR_FRAME_SAMPLE` records: BGRA sample counts, average RGB per three horizontal bands, blue/magenta-pixel counts, VideoToolbox epoch, output color-space tags and source attachment metadata.
- `COLOR_EPOCH`: new decoder SPS/PPS signatures and stable FNV-1a hashes, dimensions, decoder backend. Existing parser/NAL/IDR telemetry remains unchanged.
- `COLOR_ISSUE_*_pre8MiB_post8MiB.h264`: reserved manual-mark input, independent of the six routine decoder evidence windows. Max three per app session (bounded storage). Note: the segment may need joining with preceding SPS/PPS records for independent playback.
- `images/color_normal_*_decoded.png` / `images/color_issue_*_decoded.png`: exact app-decoded source before the SwiftUI filter (PNG avoids JPEG chroma artifacts).
- `images/color_*_hud_last_sent.jpg`: actual last successful outbound HUD JPEG, distinct from a newly rendered image.
- `images/color_*_rendered.jpg`: freshly composited 480x240 map + overlay.
- `images/color_*_next_decoded.png`: next decoded frame after the marker, if produced.
- `iphone_state.txt`, `HUD_app_session.log`, `adapter/` snapshots, rolling raw buffers.

## Interpretation
- Normal native CarPlay image + abnormal decoded PNG indicates corruption at/after mirroring or decoding, but not which of these solely from a PNG. Reconstruct raw H.264 `COLOR_ISSUE_*` and align with frame/epoch logs.
- Abnormal decoded PNG + abnormal filtered/HUD JPEG means the error exists before the map filter.
- Normal decoded PNG + abnormal rendered JPEG implicates map filter/compositing.
- Compare color metadata, reference-chain events, raw H.264 reconstructability, and SPS/PPS changes at the time of fault. A changed pixel histogram is evidence only; **it never triggers automatic recovery**.

This is a diagnostic-only release. It does not modify U2W firmware, Auto Map startup, GPS, OBD, navigation or Bluetooth ambient-light control. Diagnostic images and raw CarPlay stream may contain identifiable streets and other personal information: share privately, **not through a public GitHub commit**. The diagnostic ZIP is generated on the iPhone, not stored in the source repository.

The complete source ZIP should be copied into your existing GitHub Desktop clone (keep its `.git` directory) and committed/pushed. This is a source package, *not* a signed TestFlight binary. Verify iOS CI before running the manual TestFlight workflow.
