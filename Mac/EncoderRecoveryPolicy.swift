import Foundation
import VideoToolbox

/// Pure state machine tracking VideoToolbox encode failures, HEVC -> H.264
/// fallback, and bounded H.264 encoder session recovery with backoff.
///
/// The caller owns locking (`pipelineLock`) and all side effects.
struct EncoderRecoveryPolicy {
    enum Action: Equatable {
        case none
        case fallbackToH264
        case recover(attempt: Int, delay: TimeInterval, disableLowLatency: Bool, status: OSStatus)
        case giveUp(status: OSStatus, attempts: Int)
    }

    static let fatalSessionStatuses: Set<OSStatus> = [
        kVTInvalidSessionErr,
        kVTVideoEncoderMalfunctionErr,
        kVTVideoEncoderNotAvailableNowErr,
        kVTSessionMalfunctionErr,
    ]

    let consecutiveFailureThreshold: Int
    let fatalFailureThreshold: Int
    let maxRecoveries: Int
    let backoffDelays: [TimeInterval]

    private(set) var consecutiveFailures = 0
    private(set) var recoveryAttempts = 0
    private(set) var recoveryInFlight = false
    private(set) var hevcFailed = false
    private(set) var lowLatencyDisabled = false
    private(set) var givenUp = false

    init(
        consecutiveFailureThreshold: Int = 30,
        fatalFailureThreshold: Int = 3,
        maxRecoveries: Int = 3,
        backoffDelays: [TimeInterval] = [0.5, 1.5, 3.0]
    ) {
        precondition(consecutiveFailureThreshold > 0)
        precondition(fatalFailureThreshold > 0)
        precondition(maxRecoveries >= 0)
        self.consecutiveFailureThreshold = consecutiveFailureThreshold
        self.fatalFailureThreshold = fatalFailureThreshold
        self.maxRecoveries = maxRecoveries
        self.backoffDelays = backoffDelays
    }

    mutating func record(succeeded: Bool, status: OSStatus, isHEVC: Bool) -> Action {
        if succeeded {
            consecutiveFailures = 0
            recoveryAttempts = 0
            recoveryInFlight = false
            givenUp = false
            return .none
        }

        consecutiveFailures += 1
        if recoveryInFlight || givenUp {
            return .none
        }

        if isHEVC && !hevcFailed {
            guard consecutiveFailures >= consecutiveFailureThreshold else {
                return .none
            }
            hevcFailed = true
            consecutiveFailures = 0
            recoveryInFlight = true
            return .fallbackToH264
        }

        let threshold = Self.fatalSessionStatuses.contains(status)
            ? fatalFailureThreshold
            : consecutiveFailureThreshold
        guard consecutiveFailures >= threshold else {
            return .none
        }

        return beginRecoveryOrGiveUp(status: status)
    }

    mutating func recordRecoverySetupFailure(status: OSStatus) -> Action {
        recoveryInFlight = false
        consecutiveFailures = 0
        if givenUp {
            return .none
        }
        return beginRecoveryOrGiveUp(status: status)
    }

    mutating func recoveryFinished() {
        recoveryInFlight = false
        consecutiveFailures = 0
    }

    mutating func resetConsecutiveFailures() {
        consecutiveFailures = 0
    }

    mutating func markHEVCFailed() {
        hevcFailed = true
    }

    private mutating func beginRecoveryOrGiveUp(status: OSStatus) -> Action {
        if recoveryAttempts >= maxRecoveries {
            givenUp = true
            return .giveUp(status: status, attempts: recoveryAttempts)
        }
        recoveryAttempts += 1
        consecutiveFailures = 0
        recoveryInFlight = true
        if recoveryAttempts >= 2 {
            lowLatencyDisabled = true
        }
        let delay = backoffDelays.isEmpty
            ? 0.5
            : backoffDelays[min(recoveryAttempts - 1, backoffDelays.count - 1)]
        return .recover(
            attempt: recoveryAttempts,
            delay: delay,
            disableLowLatency: lowLatencyDisabled,
            status: status
        )
    }
}
