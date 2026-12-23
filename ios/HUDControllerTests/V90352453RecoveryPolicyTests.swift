import Foundation
import XCTest
@testable import HUDController

final class V90352453RecoveryPolicyTests: XCTestCase {
    func testOnlyFirstValidatedIDRSliceCanWin() {
        XCTAssertTrue(LiveMapRecoveryPolicy.startsIDR(Data([0x65, 0x88])))
        XCTAssertFalse(LiveMapRecoveryPolicy.startsIDR(Data([0x65, 0x40])))
        XCTAssertFalse(LiveMapRecoveryPolicy.startsIDR(Data([0x41, 0x88])))
        XCTAssertFalse(LiveMapRecoveryPolicy.startsIDR(Data([0x65])))
    }

    func testStationaryGraceExpiresAndRequiresLiveTransport() {
        for stopped in [false, true] {
            for live in [false, true] {
                let ttl = LiveMapRecoveryPolicy.displayLifetime(stopped: stopped, live: live)
                XCTAssertEqual(ttl, stopped && live ? 4.0 : 1.5)
            }
        }
    }

    func testCorruptHistoryVetoEvenWithAnIDR() {
        var stats = H264MainVideoSanitizerStats()
        stats.acceptedIDR = 1
        stats.acceptedSPS = 1
        stats.acceptedPPS = 1
        stats.waitingForReferenceIDR = false
        XCTAssertTrue(LiveMapRecoveryPolicy.canReplayColorHistory(stats))
        let keys: [WritableKeyPath<H264MainVideoSanitizerStats, Int>] = [\.frameNumDiscontinuities, \.foreignReferenceRejects, \.continuityQuarantineChainShifts]
        for key in keys {
            var faulty = stats
            faulty[keyPath: key] = 1
            XCTAssertFalse(LiveMapRecoveryPolicy.canReplayColorHistory(faulty))
        }
    }
}
