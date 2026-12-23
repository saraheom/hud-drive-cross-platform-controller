import Foundation
import XCTest
@testable import HUDController

final class V90352439ManualColorRecoveryTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testManualActionIsExplicitAndIdlePathIsUnmodified() throws {
        let app = try source("HUDController/App/AppState.swift")
        let video = try source("HUDController/MapMode/U2WMainVideoClient.swift")
        let ui = try source("HUDController/UI/NavigationHUDPreviewCard.swift")
        XCTAssertTrue(ui.contains("Recover Live Map Colors (test)"))
        XCTAssertTrue(ui.contains(".disabled(!state.mainVideo.canRequestManualColorRecovery || state.liveMapDiagnosticCollecting)"))
        XCTAssertTrue(app.contains("func recoverLiveMapColorsManually()"))
        XCTAssertTrue(app.contains("recordLiveMapColorCheckpoint(isFault: true)"))
        XCTAssertTrue(video.contains("func requestManualColorRecovery() -> Bool"))
        XCTAssertTrue(video.contains("maximumManualColorRecoveryAttempts = 2"))
        XCTAssertTrue(video.contains("manualColorRecoveryCooldown: TimeInterval = 90"))
        XCTAssertTrue(video.contains("UIApplication.shared.applicationState == .active"))
        XCTAssertTrue(video.contains(#"transportPhase == "LIVE""#))
    }

    func testExistingDecoderAndAdapterArePreservedWithoutProvenAnchor() throws {
        let video = try source("HUDController/MapMode/U2WMainVideoClient.swift")
        XCTAssertTrue(video.contains("let probe = H264MainVideoSanitizer()"))
        XCTAssertTrue(video.contains("let provedIDR = probe.stats.acceptedIDR > 0"))
        XCTAssertTrue(video.contains("!probe.stats.waitingForReferenceIDR"))
        XCTAssertTrue(video.contains("MANUAL_COLOR_RECOVERY SKIPPED no_validated_idr_decoder_preserved"))
        XCTAssertTrue(video.contains("MANUAL_COLOR_RECOVERY SKIPPED overlap_not_proven_decoder_preserved"))
        XCTAssertTrue(video.contains("MANUAL_COLOR_RECOVERY RESET_ATTEMPTED verified_history_idr_preserved_tcp"))
        XCTAssertTrue(video.contains("manualColorRecoveryRequested = manualColorRecovery"))
        XCTAssertFalse(video.contains(#"self.feedStartupBytes(bridge, generation: self.connectionGeneration, source: "manual-color-no-idr-live-bridge")"#))
        XCTAssertTrue(video.contains("manualColorRecoveryAwaitingFrame"))
        XCTAssertTrue(video.contains("decoded_frame_confirmed"))
    }
}
