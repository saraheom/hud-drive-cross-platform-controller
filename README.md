# HUD Controller v90.35.3.24.53

See [release notes and parked checks](V90_35_3_24_53_RELEASE.md) for the current test version. Keep the existing U2W installation.

## Previous release history

## HUD Controller — Full repository source, v90.35.3.24.37 (Custom Filter + Video Recovery)

This is a **complete, ready-to-copy repository source tree**, not an installer-only update. The changes have already been applied to the Swift source files and the selected HUD/navigation app icon has been installed in `Assets.xcassets/AppIcon.appiconset`.

## Included changes

- `Map appearance` options: Follow source, Dark HUD, Light HUD, and **Custom**. Route Spotlight is retired.
- Custom expands sliders for brightness, contrast, saturation, and optional black dimming; Dark HUD defaults, reset button, persistent per-preset values, and migration from the previous Route Spotlight selection.
- A locked-phone/VideoToolbox `-12911` malfunction recovery path with nonblocking stalled-frame handling and a bounded independent video-worker supervisor. Existing physical HUD JPEG, OBD, and navigation rendering paths are preserved.
- The selected third ice-blue/black HUD windshield + navigation-arrow app icon.
- Existing U2W v8.40 firmware remains unchanged.
- GitHub Actions `ios-ci.yml` remains configured with a `push:` trigger for automatic CI runs.

## GitHub Desktop: copy, commit, push

1. Extract the ZIP to a temporary folder **outside your GitHub repository**.
2. In GitHub Desktop, select `saraheom/hud-drive-cross-platform-controller`, choose `main`, and **Fetch/Pull origin** first. Ensure you have no uncommitted changes you need to preserve.
3. In File Explorer, open the extracted `hud-drive-cross-platform-controller` folder. Select *all contents* (including `.github`), copy them, and paste them **inside your current repository's root folder**. Choose **Replace files in destination**.
4. **Do not overwrite or delete your `.git` directory.** The ZIP intentionally contains no `.git` metadata.
5. In GitHub Desktop review Changes. Confirm real modifications to `ios/HUDController/Models/HudMapModeSettings.swift`, `ios/HUDController/UI/NavigationHUDPreviewCard.swift`, `ios/HUDController/MapMode/HudMapModeCanvas.swift`, `ios/HUDController/MapMode/U2WMainVideoClient.swift`, `ios/HUDControllerTests/...`, and the app icon image.
6. Commit to `main`, then Push origin. Check GitHub Actions iOS CI; run TestFlight **only after CI passes**.

**No Python, PowerShell, patch installer, or build step is required before GitHub Desktop commit.** Root helper scripts from prior releases remain in the tree only for historical compatibility and are **not** needed to install this ZIP.

The retired `HudRouteSpotlightProcessor.swift` is replaced by an inert two-line source placeholder so copying over an older checkout removes its implementation without requiring a separate file-deletion step.

## Validation / limits

The archived complete repository source was reconciled with the latest available Swift source revisions and release scripts. The existing source-assertion preflight passed **1,202 static assertions, zero mismatches**. Xcode compilation, full XCTest execution, signed TestFlight upload, physical CarPlay continuity, and iOS locked-phone background scheduling have **not** been verified here. iOS can suspend background work; this cannot guarantee perpetual live map rendering during an arbitrarily long phone lock.
