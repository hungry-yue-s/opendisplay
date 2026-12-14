import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

@main
struct EncoderRecoveryChecks {
    static func main() throws {
        var count = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            count += 1
            print("PASS \(message)")
        }

        // 1. HEVC -> H.264 fallback after 30 failures
        do {
            var policy = EncoderRecoveryPolicy()
            for _ in 1..<30 {
                check(policy.record(succeeded: false, status: noErr, isHEVC: true) == .none, "HEVC waits before 30 failures")
            }
            check(policy.record(succeeded: false, status: noErr, isHEVC: true) == .fallbackToH264, "HEVC falls back at 30")
            check(policy.hevcFailed && policy.recoveryInFlight, "HEVC fallback marks state")
            check(policy.record(succeeded: false, status: noErr, isHEVC: true) == .none, "ignores frames while recovery in flight")
        }

        // 2. H.264 fatal status recovery with backoff and giveUp
        do {
            var policy = EncoderRecoveryPolicy()
            for status in [kVTInvalidSessionErr, kVTVideoEncoderMalfunctionErr, kVTVideoEncoderNotAvailableNowErr, kVTSessionMalfunctionErr] {
                var p = EncoderRecoveryPolicy()
                _ = p.record(succeeded: false, status: status, isHEVC: false)
                _ = p.record(succeeded: false, status: status, isHEVC: false)
                check(p.record(succeeded: false, status: status, isHEVC: false) == .recover(attempt: 1, delay: 0.5, disableLowLatency: false, status: status),
                      "fatal status \(status) triggers recovery at 3")
            }

            for attempt in 1...3 {
                _ = policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false)
                _ = policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false)
                let expectedDelay = [0.5, 1.5, 3.0][attempt - 1]
                let expectedLowLatencyDisabled = attempt >= 2
                check(
                    policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false)
                        == .recover(attempt: attempt, delay: expectedDelay, disableLowLatency: expectedLowLatencyDisabled, status: kVTVideoEncoderNotAvailableNowErr),
                    "H.264 recovery attempt \(attempt)"
                )
                policy.recoveryFinished()
            }
            _ = policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false)
            _ = policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false)
            check(
                policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false)
                    == .giveUp(status: kVTVideoEncoderNotAvailableNowErr, attempts: 3),
                "gives up after 3 recovery attempts"
            )
        }

        // 3. Non-fatal status waits for 30 failures
        do {
            var policy = EncoderRecoveryPolicy()
            for _ in 1..<30 {
                _ = policy.record(succeeded: false, status: noErr, isHEVC: false)
            }
            check(
                policy.record(succeeded: false, status: noErr, isHEVC: false)
                    == .recover(attempt: 1, delay: 0.5, disableLowLatency: false, status: noErr),
                "non-fatal status waits 30 frames"
            )
        }

        // 4. Success resets counters while keeping sticky fallbacks
        do {
            var policy = EncoderRecoveryPolicy()
            for _ in 0..<30 { _ = policy.record(succeeded: false, status: noErr, isHEVC: true) }
            policy.recoveryFinished()
            for _ in 0..<2 {
                for _ in 0..<3 { _ = policy.record(succeeded: false, status: kVTVideoEncoderNotAvailableNowErr, isHEVC: false) }
                policy.recoveryFinished()
            }
            check(policy.record(succeeded: true, status: noErr, isHEVC: false) == .none, "success returns none")
            check(policy.consecutiveFailures == 0 && policy.recoveryAttempts == 0 && !policy.recoveryInFlight && !policy.givenUp,
                  "success resets transient failure counters")
            check(policy.hevcFailed && policy.lowLatencyDisabled, "success keeps sticky fallbacks")
        }

        // 5. Setup failure backoff and giveUp
        do {
            var policy = EncoderRecoveryPolicy()
            check(policy.recordRecoverySetupFailure(status: kVTVideoEncoderNotAvailableNowErr)
                == .recover(attempt: 1, delay: 0.5, disableLowLatency: false, status: kVTVideoEncoderNotAvailableNowErr), "setup failure 1")
            check(policy.recordRecoverySetupFailure(status: kVTVideoEncoderNotAvailableNowErr)
                == .recover(attempt: 2, delay: 1.5, disableLowLatency: true, status: kVTVideoEncoderNotAvailableNowErr), "setup failure 2")
            check(policy.recordRecoverySetupFailure(status: kVTVideoEncoderNotAvailableNowErr)
                == .recover(attempt: 3, delay: 3.0, disableLowLatency: true, status: kVTVideoEncoderNotAvailableNowErr), "setup failure 3")
            check(policy.recordRecoverySetupFailure(status: kVTVideoEncoderNotAvailableNowErr)
                == .giveUp(status: kVTVideoEncoderNotAvailableNowErr, attempts: 3), "setup failure gives up")
        }

        // 6. Optional real VideoToolbox 50-cycle session churn smoke test
        if CommandLine.arguments.contains("--vt-smoke") {
            let width = 3200
            let height = 2136
            var pixelBufferOut: CVPixelBuffer?
            let pbStatus = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                &pixelBufferOut
            )
            check(pbStatus == kCVReturnSuccess && pixelBufferOut != nil, "allocated 3200x2136 420v test pixel buffer")
            let pixelBuffer = pixelBufferOut!

            for iteration in 1...50 {
                var sessionOut: VTCompressionSession?
                let spec = [
                    kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue!
                ] as CFDictionary
                let createStatus = VTCompressionSessionCreate(
                    allocator: nil,
                    width: Int32(width),
                    height: Int32(height),
                    codecType: kCMVideoCodecType_H264,
                    encoderSpecification: spec,
                    imageBufferAttributes: nil,
                    compressedDataAllocator: nil,
                    outputCallback: nil,
                    refcon: nil,
                    compressionSessionOut: &sessionOut
                )
                precondition(createStatus == noErr && sessionOut != nil, "iteration \(iteration) create failed: \(createStatus)")
                let session = sessionOut!

                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 3600 as CFNumber)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 60 as CFNumber)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: 18_000_000 as CFNumber)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFNumber)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)

                let prepStatus = VTCompressionSessionPrepareToEncodeFrames(session)
                precondition(prepStatus == noErr, "iteration \(iteration) prepare failed: \(prepStatus)")

                let sema = DispatchSemaphore(value: 0)
                var cbStatus: OSStatus = kVTVideoEncoderMalfunctionErr
                var gotBuffer = false
                let pts = CMTime(value: Int64(iteration), timescale: 60)
                let submitStatus = VTCompressionSessionEncodeFrame(
                    session,
                    imageBuffer: pixelBuffer,
                    presentationTimeStamp: pts,
                    duration: .invalid,
                    frameProperties: nil,
                    infoFlagsOut: nil
                ) { status, _, buffer in
                    cbStatus = status
                    gotBuffer = (buffer != nil)
                    sema.signal()
                }
                precondition(submitStatus == noErr, "iteration \(iteration) submit failed: \(submitStatus)")
                let completeStatus = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                precondition(completeStatus == noErr, "iteration \(iteration) complete failed: \(completeStatus)")
                _ = sema.wait(timeout: .now() + 5)
                precondition(cbStatus == noErr && gotBuffer, "iteration \(iteration) encode callback failed: status=\(cbStatus) gotBuffer=\(gotBuffer)")
                VTCompressionSessionInvalidate(session)
            }
            check(true, "VideoToolbox 50-cycle 3200x2136 H264 create/encode/invalidate smoke test")
        }

        print("\(count) encoder recovery checks passed")
    }
}
