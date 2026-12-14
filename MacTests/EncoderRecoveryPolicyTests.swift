import XCTest
import VideoToolbox

final class EncoderRecoveryPolicyTests: XCTestCase {
    func testHEVCFallsBackToH264After30Failures() {
        var policy = EncoderRecoveryPolicy()

        for i in 1..<30 {
            XCTAssertEqual(
                policy.record(succeeded: false, status: noErr, isHEVC: true),
                .none,
                "unexpected action at failure \(i)"
            )
        }

        XCTAssertEqual(
            policy.record(succeeded: false, status: noErr, isHEVC: true),
            .fallbackToH264
        )
        XCTAssertTrue(policy.hevcFailed)
        XCTAssertTrue(policy.recoveryInFlight)
        XCTAssertEqual(
            policy.record(succeeded: false, status: noErr, isHEVC: true),
            .none
        )
    }

    func testH264FatalStatusTriggersBoundedRecoveryWithBackoff() {
        var policy = EncoderRecoveryPolicy()

        for status in [
            kVTVideoEncoderMalfunctionErr,
            kVTVideoEncoderNotAvailableNowErr,
            kVTInvalidSessionErr,
            kVTSessionMalfunctionErr,
        ] {
            var p = EncoderRecoveryPolicy()
            XCTAssertEqual(p.record(succeeded: false, status: status, isHEVC: false), .none)
            XCTAssertEqual(p.record(succeeded: false, status: status, isHEVC: false), .none)
            XCTAssertEqual(
                p.record(succeeded: false, status: status, isHEVC: false),
                .recover(attempt: 1, delay: 0.5, disableLowLatency: false, status: status)
            )
        }

        // Attempt 1
        XCTAssertEqual(policy.record(succeeded: false, status: kVTVideoEncoderMalfunctionErr, isHEVC: false), .none)
        XCTAssertEqual(policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false), .none)
        XCTAssertEqual(
            policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false),
            .recover(attempt: 1, delay: 0.5, disableLowLatency: false, status: kVTVideoEncoderNotAvailableNowErr)
        )
        // Extra failures ignored while recovery is in flight
        XCTAssertEqual(
            policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false),
            .none
        )
        policy.recoveryFinished()

        // Attempt 2 disables low-latency rate control
        XCTAssertEqual(policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false), .none)
        XCTAssertEqual(policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false), .none)
        XCTAssertEqual(
            policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false),
            .recover(attempt: 2, delay: 1.5, disableLowLatency: true, status: kVTVideoEncoderNotAvailableNowErr)
        )
        policy.recoveryFinished()

        // Attempt 3
        XCTAssertEqual(policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false), .none)
        XCTAssertEqual(policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false), .none)
        XCTAssertEqual(
            policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false),
            .recover(attempt: 3, delay: 3.0, disableLowLatency: true, status: kVTVideoEncoderNotAvailableNowErr)
        )
        policy.recoveryFinished()

        // Exhausted maxRecoveries (3) -> giveUp
        XCTAssertEqual(policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false), .none)
        XCTAssertEqual(policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false), .none)
        XCTAssertEqual(
            policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false),
            .giveUp(status: kVTVideoEncoderNotAvailableNowErr, attempts: 3)
        )
        XCTAssertTrue(policy.givenUp)
    }

    func testNonFatalStatusWaitsFor30ConsecutiveFailures() {
        var policy = EncoderRecoveryPolicy()

        for _ in 1..<30 {
            XCTAssertEqual(policy.record(succeeded: false, status: noErr, isHEVC: false), .none)
        }
        XCTAssertEqual(
            policy.record(succeeded: false, status: noErr, isHEVC: false),
            .recover(attempt: 1, delay: 0.5, disableLowLatency: false, status: noErr)
        )
    }

    func testSuccessResetsAttemptsWhileKeepingFallbacksSticky() {
        var policy = EncoderRecoveryPolicy()

        for _ in 0..<30 {
            _ = policy.record(succeeded: false, status: noErr, isHEVC: true)
        }
        policy.recoveryFinished()

        // Two H.264 fatal recoveries so lowLatencyDisabled flips true
        for _ in 0..<2 {
            for _ in 0..<3 {
                _ = policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false)
            }
            policy.recoveryFinished()
        }
        XCTAssertTrue(policy.hevcFailed)
        XCTAssertTrue(policy.lowLatencyDisabled)
        XCTAssertEqual(policy.recoveryAttempts, 2)

        // One successful frame resets failure & attempt counters, keeps sticky fallbacks
        XCTAssertEqual(policy.record(succeeded: true, status: noErr, isHEVC: false), .none)
        XCTAssertEqual(policy.consecutiveFailures, 0)
        XCTAssertEqual(policy.recoveryAttempts, 0)
        XCTAssertFalse(policy.recoveryInFlight)
        XCTAssertFalse(policy.givenUp)
        XCTAssertTrue(policy.hevcFailed)
        XCTAssertTrue(policy.lowLatencyDisabled)
    }

    func testRecoverySetupFailureAdvancesAndGivesUp() {
        var policy = EncoderRecoveryPolicy()

        XCTAssertEqual(
            policy.recordRecoverySetupFailure(status: kVTVideoEncoderNotAvailableNowErr),
            .recover(attempt: 1, delay: 0.5, disableLowLatency: false, status: kVTVideoEncoderNotAvailableNowErr)
        )
        XCTAssertEqual(
            policy.recordRecoverySetupFailure(status: kVTVideoEncoderNotAvailableNowErr),
            .recover(attempt: 2, delay: 1.5, disableLowLatency: true, status: kVTVideoEncoderNotAvailableNowErr)
        )
        XCTAssertEqual(
            policy.recordRecoverySetupFailure(status: kVTVideoEncoderNotAvailableNowErr),
            .recover(attempt: 3, delay: 3.0, disableLowLatency: true, status: kVTVideoEncoderNotAvailableNowErr)
        )
        XCTAssertEqual(
            policy.recordRecoverySetupFailure(status: kVTVideoEncoderNotAvailableNowErr),
            .giveUp(status: kVTVideoEncoderNotAvailableNowErr, attempts: 3)
        )
        XCTAssertEqual(
            policy.recordRecoverySetupFailure(status: kVTVideoEncoderNotAvailableNowErr),
            .none
        )
    }
}
