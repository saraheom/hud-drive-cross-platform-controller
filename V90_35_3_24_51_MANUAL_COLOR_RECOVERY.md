# HUD Controller v90.35.3.24.51 — Manual Color-Chain Recovery Test

This full-repository source package is built directly on the previously delivered v90.35.3.24.50 ColorChainDiagnostics full-repository ZIP, with the tested iOS 27 build workflows left unchanged.

## Scope (conservative)

The change is **manual and opt-in only**. Normal live-map capture, the 15-FPS software-preferred decoder, color sampling, HUD JPEG output, OBD, Bluetooth, ambient lighting, navigation, and adapter-side v8.40 firmware remain unchanged.

In **Navigation → Custom Map Mode → Live Map Color Diagnosis** there is one additional button: **Recover Live Map Colors (test)**.

The control is enabled only when: the app is foreground/active, MainVideo TCP is connected, a recently decoded frame is available, and the MainVideo stream is LIVE. Maximum **two attempts per Map Mode session**, with **90-second cooldown**. It is disabled during diagnostic ZIP export.

When pressed, the app first creates the existing lossless *before* color-fault PNG, composed JPEG, and reserved H.264 evidence marker. It then runs the **existing read-only, same-TCP previous/current generation bootstrap** (manual fetch uses at most one request per snapshot, 3-second request / 5-second resource timeouts). It buffers the live stream briefly while proving byte overlap, and on the worker serial queue checks the snapshot history with the normal H.264 sanitizer.

**Only if a matching live-byte overlap AND a real sanitized SPS/PPS/IDR reference chain have been demonstrated** does it reset the *iPhone-side* VideoToolbox decoder and feed the overlapping historical stream back into the standard sanitizer. This is *not* a CarPlay source restart, adapter restart, HUD mode change, Bluetooth change, or MJPEG relay reconnect.

If there is **no overlap, no snapshot, no validated IDR, an interrupted manual test, or the bounded buffer fills**, the experiment aborts without a manual decoder reset and consumes only the buffered live bytes. A skipped recovery does **not** prove the original stream is uncorrupted. An accepted recovery does **not** prove color accuracy either: inspect the next captured PNG and the physical HUD. If VideoToolbox cannot decode after a reset, the normal app recovery path applies; it may briefly show the existing fallback until a usable IDR arrives.

## Tomorrow's comparison while safely parked

1. With normal colors, press **Capture Normal Reference** once before driving.
2. When the map changes colors, park, keep the CarPlay main screen in its current state, and press **Recover Live Map Colors (test)**. The button automatically captures a fault marker *before* the recovery attempt.
3. Observe the status line: either `No safe IDR/overlap • original decoder preserved`, `Decoded frame resumed • compare map colors`, or a timeout/error. A failed/skipped attempt is useful evidence; do **not** spam attempts.
4. If colors become normal, press **Capture Normal Reference** once more. If they remain wrong, you can use your established CarPlay-home-and-back workaround after collecting evidence.
5. **Collect Diagnostic ZIP** and **Share Diagnostic ZIP**, then also export the HUD app log. Diagnostic data may contain map and route locations; do not commit it to a public repository.

## Performance and risk

- **No automatic color classification, second decoder, periodic checks, or new work per video frame.** Only existing diagnostics continue to run as before.
- On user request only, a bounded 8+8 MiB historical file read / sanitizer scan and up to 16 MiB of temporary live TCP bridging can temporarily increase memory/CPU and pause the live-map preview. It should be tested while parked.
- A successful validated refresh may still fail to return new frames; app status records whether a decoded frame actually resumed. This is an experimental field test, not a guaranteed fix.
- Existing watchdog behavior is temporarily deferred only during the bounded manual snapshot fetch, to avoid classifying the intentional test pause as a stalled decode. Normal supervision resumes immediately afterward or after the 25-second guard.

## Files changed relative to the prior full ZIP

- `ios/HUDController/MapMode/U2WMainVideoClient.swift`: manual gated same-TCP recovery + verified historical IDR preflight, status, cooldown, logging and bounded lifecycle cancellation.
- `ios/HUDController/App/AppState.swift`: automatic *before* evidence capture and user-action forwarding; log version string updated.
- `ios/HUDController/UI/NavigationHUDPreviewCard.swift`: manual recovery button and status within the existing Color Diagnosis section.
- `ios/HUDControllerTests/V90352439ManualColorRecoveryTests.swift`: source regression tests for user-only initiation and fail-safe guards.
- `V90_35_3_24_51_MANUAL_COLOR_RECOVERY.md`: these notes.

## Build verification

Linux Swift syntax parser and existing source-assertion preflight pass. macOS / Xcode 27 build, full XCTest and physical HUD test **cannot** be verified here and should be run by iOS CI before TestFlight. Do not infer success from the ZIP alone.

## GitHub Desktop workflow

Copy **all** extracted repository contents over the existing GitHub Desktop clone, keeping its `.git` directory. Review actual `.swift` changes, commit to `main`, and push. No updater/PowerShell patch command is required. Once the iOS 27 CI workflow passes, manually run TestFlight.
