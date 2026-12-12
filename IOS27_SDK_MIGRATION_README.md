# HUD Controller — iOS 27 SDK migration (2026-11-22)

This ZIP contains the complete source tree. Its files are **already updated**:
no installer, updater, command-line patch, or generated diff needs to run.

## Purpose

Apple build 1134 (version 1.0) was successfully delivered but warned that
starting April 2027, uploads must use the iOS 27 SDK or newer.

This update migrates the **field-tested ambient-compatible iOS app** used in the
existing CI and TestFlight workflows from macOS 26/Xcode 26 to GitHub's generally
available `xcode-27` runner. It selects the stable Xcode 27.2 app when installed.

The app continues to use the original `ios/project-ios26-ambient.yml` filename,
the `AMBIENT_IOS26_TEST` conditional compilation symbol, and the **iOS 17 minimum
OS requirement**. Those names preserve the established source split; they do not
select the actual SDK. The toolchain determines the SDK (27.x). Renaming these
would risk breaking legacy conditional compilation with no benefit for Apple's warning.

The production workflows are still located at:

- `.github/workflows/ios-ci.yml` — automatically runs when iOS source changes are pushed.
- `.github/workflows/ios-testflight-ambient-ios26.yml` — manually triggered upload;
  its *display name* now says iOS 27 SDK. The path stays unchanged to preserve links.

The separate manual iOS 27 ScreenCaptureKit research workflow remains isolated.
This SDK migration does not activate native screen capture or change H.264 background
life-cycle behavior, BLE, OBD, or the U2W v8.40 firmware.

## Required launch screen and proof of SDK

Both XcodeGen configurations already specify `UILaunchScreen: {}`. The CI workflow
checks the generated property list. The TestFlight workflow checks the signed
archive's `DTSDKName` is `iphoneos27.x` and checks for `UILaunchScreen`. This is
important because Apple's ITMS-90725 warning depends on the build SDK, and iOS 27
submissions require a launch-screen declaration (ITMS-90870).

## Install through GitHub Desktop on Windows

1. **Pull latest** `main` in GitHub Desktop and ensure you have no unrelated edits.
2. Extract this ZIP; copy the *contents* of the `hud-drive-cross-platform-controller`
   folder over the root of your local checkout, replacing files. Keep `.git` intact.
3. Confirm GitHub Desktop shows modified workflow files; review, commit, and push.
4. Open the existing iOS CI workflow link and make sure Xcode 27.x + simulator tests pass.
5. Only after CI passes, manually start the existing ambient TestFlight workflow.
6. Inspect the CI logs and uploaded archive check: `Archived SDK: iphoneos27.x`.

No Apple signing secrets or bundle IDs change. Build number remains driven by the
existing TestFlight workflow. The old `ios-testflight.yml` full-capture workflow
is separate and is not the field-tested ambient production path.

## Limitations

Static tests can run outside macOS, but this environment cannot execute Xcode 27,
iOS Simulator tests, signing, or App Store Connect validation. The first GitHub
Actions run is the integration test. Do not assume upload success until GitHub
Actions and App Store Connect confirm it.

Validation in this container: the active `scripts/validate_swift_test_source_assertions.py`
check passed with 1,202 assertions and zero mismatches, and the updated
`tests/test_v891_ios26_ambient.py` passed. The broader historic Python test
suite is **not part of the active iOS CI workflow**: it has 22 old source-string
assertions that already failed in the unchanged previous full-repository ZIP.
Both the old ZIP and this updated tree report 640 passed, 22 failed, 3 skipped.
These historical failures were not hidden, changed, or used to skip the real
Xcode/Swift compilation checks that must run in GitHub Actions.

Official background:
- https://developer.apple.com/app-store/submitting/
- https://developer.apple.com/documentation/technotes/tn3208-preparing-your-apps-launch-screen-to-meet-app-store-requirements
- https://github.blog/changelog/2026-10-15-xcode-27-runner-image-generally-available/
