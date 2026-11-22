# HUD Controller v90.35.3.24.37 — locked-phone recovery + Custom Map Filter

Reviewed upstream repository: `saraheom/hud-drive-cross-platform-controller`, main commit `6120dd9dc81f29f4a71d52721b95244d1c59c1c2` (21 November 2026). The updater verifies the exact Git blob hashes of every source file it replaces. Do not overwrite an older/newer checkout without reconciling source changes.

## Changes

**Video supervisor:** An independent main-actor loop pings the MainVideo serial queue. If decoding has stopped and a worker ping is unanswered for >10 seconds, it retires that worker without waiting synchronously for VideoToolbox, then opens a fresh iPhone-side TCP receiver and read-only bootstrap. The v8.31 source-silence and terminal-TCP cases also get bounded replacement instead of waiting forever. Up to three replacements are permitted per rolling 10-minute window (maximum four per Map Mode session), with a 30-second cooldown. The lifetime cap prevents accumulating orphaned VideoToolbox workers if iOS refuses to release an old blocked queue. Apple iOS may suspend the whole application after the finite background-task allowance; this patch cannot override iOS background execution limits.

**Fatal VideoToolbox malfunction:** Both decode submission and output callback `-12911` trigger recovery immediately, as already happens for invalid session `-12903`. A blocking VideoToolbox delayed-frame wait has been removed from the video transport worker's soft-flush path. This is intended to avoid leaving the TCP queue unresponsive after phone lock.

**Map style:** `Route Spotlight (experimental)` is replaced by **Custom**. Selecting Custom opens four sliders:
- Brightness: -0.70 to +0.25 (default **-0.30**)
- Contrast: 0.70× to 1.80× (default **1.18×**)
- Saturation: 0.00× to 1.60× (default **0.82×**)
- Extra dimming: 0–50% (default **0%**)

Defaults reproduce Dark HUD. `Reset to Dark HUD values` restores those four settings. Changes are applied only to the live CarPlay map image, not the speed, turn, music or OBD overlay. Values are persisted in UserDefaults and each map-layout preset. Previously selected `routeSpotlight` preferences migrate to Custom with Dark HUD defaults. The unused route detector source file is deleted and its older unit test is replaced with Custom-map and video-supervisor regression checks.

Adapter firmware (U2W v8.40) remains unchanged. This release does not modify the MJPEG HUD frame relay or navigation/speed-limit engines.

## Install into your existing GitHub Desktop clone

**IMPORTANT: Extract this ZIP outside your GitHub repository.** Copying scripts into the repository and pushing them alone will not update the app. Open PowerShell in the extracted folder and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\apply_and_push.ps1 -RepoPath "C:\path\to\hud-drive-cross-platform-controller"
```

The script fetches `origin/main` (fast-forward only), verifies all six reviewed Swift file SHA values, modifies **five actual Swift files**, deletes the old `HudRouteSpotlightProcessor.swift`, runs the repository's existing source-assertion preflight, and checks the six-file diff. You then use GitHub Desktop to **Commit to main** and **Push origin**. A `push:` trigger is already configured in `.github/workflows/ios-ci.yml`.

To **commit and push automatically** instead, use the same command with `-Push` appended. This does not modify TestFlight settings or upload a binary.

For a complete updated source ZIP without touching your existing clone, run:

```powershell
powershell -ExecutionPolicy Bypass -File .\build_full_repo.ps1
```

It clones the repository and creates `build-output/HUD_Controller_v90_35_3_24_37_FULL_SOURCE.zip` **after** applying the source patch and source-test validation. This needs Git + Python 3 on Windows.

## Testing and scope

Source patching and static Swift syntax can be checked locally. iOS Simulator compilation, XCTest, real iOS background behavior, and car hardware recovery can only be confirmed after a GitHub CI run and a parked/real-world test. Do not assume this guarantees uninterrupted video through indefinite phone lock; Apple's background limits still apply. If phone-lock hangs or process termination persist, collect a paired MainVideo/adapter diagnostic plus an iOS `.ips` crash/jetsam report.
