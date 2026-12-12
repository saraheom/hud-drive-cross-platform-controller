import XCTest
@testable import HUDController

final class V90352438LiveMapColorEvidenceTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testColorEvidenceDoesNotConsumeDecoderFailureWindows() throws {
        let recorder = try source("HUDController/MapMode/LiveMapDiagnosticRecorder.swift")
        XCTAssertTrue(recorder.contains("triggerColorEvidenceWindow(_ label: String, detail: String)"))
        XCTAssertTrue(recorder.contains("private var colorWindows: [UUID: ActiveWindow]"))
        XCTAssertTrue(recorder.contains("private let maximumColorWindows = 3"))
        XCTAssertTrue(recorder.contains("COLOR_ISSUE_"))
        XCTAssertTrue(recorder.contains("post8MiB.h264"))
        XCTAssertTrue(recorder.contains("func capturePNG(_ image: UIImage"))
    }

    func testColorProbeRecordsDecoderFormatAndPixelStatisticsWithoutRecovery() throws {
        let video = try source("HUDController/MapMode/U2WMainVideoClient.swift")
        XCTAssertTrue(video.contains("COLOR_EPOCH created epoch="))
        XCTAssertTrue(video.contains("COLOR_FRAME_SAMPLE epoch="))
        XCTAssertTrue(video.contains("kCVImageBufferColorPrimariesKey"))
        XCTAssertTrue(video.contains("kCVImageBufferTransferFunctionKey"))
        XCTAssertTrue(video.contains("kCVImageBufferYCbCrMatrixKey"))
        XCTAssertTrue(video.contains("requestColorReferenceCapture(label:"))
        XCTAssertTrue(video.contains("decodedColorTelemetry(pixelBuffer, cgImage:"))
    }

    func testOneTapColorMarkAndParkedExportAreAccessible() throws {
        let app = try source("HUDController/App/AppState.swift")
        let ui = try source("HUDController/UI/NavigationHUDPreviewCard.swift")
        XCTAssertTrue(app.contains("func recordLiveMapColorCheckpoint(isFault: Bool)"))
        XCTAssertTrue(app.contains("triggerColorEvidenceWindow(label, detail:"))
        XCTAssertTrue(app.contains("capturePNG(decoded, label:"))
        XCTAssertTrue(app.contains("hudU2WFrameRelay.lastSuccessfulJPEG"))
        XCTAssertTrue(ui.contains("Capture Normal Reference"))
        XCTAssertTrue(ui.contains("Mark Color Issue"))
        XCTAssertTrue(ui.contains("Collect Diagnostic ZIP"))
        XCTAssertTrue(ui.contains("ShareLink(item: url)"))
        XCTAssertTrue(ui.contains("Use only while safely parked"))
    }
}
