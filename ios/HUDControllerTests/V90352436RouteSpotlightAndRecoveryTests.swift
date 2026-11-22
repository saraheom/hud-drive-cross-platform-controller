import XCTest
@testable import HUDController

final class V90352436RouteSpotlightAndRecoveryTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testCustomAppearanceReplacesRetiredRouteSpotlight() throws {
        let settings = try source("HUDController/Models/HudMapModeSettings.swift")
        let canvas = try source("HUDController/MapMode/HudMapModeCanvas.swift")
        let ui = try source("HUDController/UI/NavigationHUDPreviewCard.swift")
        XCTAssertTrue(HudMapAppearance.allCases.contains(.custom))
        XCTAssertFalse(HudMapAppearance.allCases.contains { $0.rawValue == "routeSpotlight" })
        XCTAssertTrue(settings.contains("resetCustomMapFilter()"))
        XCTAssertTrue(canvas.contains(".saturation(customSaturation)"))
        XCTAssertTrue(canvas.contains(".brightness(customBrightness)"))
        XCTAssertTrue(canvas.contains(".contrast(customContrast)"))
        XCTAssertTrue(canvas.contains(".overlay(Color.black.opacity(customDimming))"))
        XCTAssertTrue(ui.contains("Custom live-map color filter"))
        XCTAssertTrue(ui.contains("Reset to Dark HUD values"))
    }

    func testBackwardsCompatibleCustomPresetValues() throws {
        let settings = try source("HUDController/Models/HudMapModeSettings.swift")
        XCTAssertTrue(settings.contains("var customMapBrightness: Double?"))
        XCTAssertTrue(settings.contains("var customMapSaturation: Double?"))
        XCTAssertTrue(settings.contains("var customMapContrast: Double?"))
        XCTAssertTrue(settings.contains("var customMapDimming: Double?"))
        XCTAssertTrue(settings.contains("raw == \"routeSpotlight\" ? .custom"))
    }

    func testMalfunctionAndIndependentWorkerRecoveryArePresent() throws {
        let video = try source("HUDController/MapMode/U2WMainVideoClient.swift")
        XCTAssertTrue(video.contains("decoderMalfunctionStatus: OSStatus = -12911"))
        XCTAssertTrue(video.contains("replaceUnresponsiveVideoWorker(reason:"))
        XCTAssertTrue(video.contains("worker.requestQueueHeartbeat(probeID)"))
        XCTAssertTrue(video.contains("retireWhenQueueAvailable()"))
        XCTAssertTrue(video.contains("supervisorCancellableConnection"))
        XCTAssertTrue(video.contains("avoiding VideoToolbox synchronous wait on TCP queue"))
        XCTAssertTrue(video.contains("beginInPlaceReadOnlyBootstrap"))
        XCTAssertTrue(video.contains("BYTE_OVERLAP_PROVEN"))
        XCTAssertTrue(video.contains("decoded_continuity_probe"))
    }
}
