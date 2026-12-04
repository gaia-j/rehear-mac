import Foundation

/// Keeps a source locked to the host clock.
///
/// For every incoming record the pipeline computes the timing error in frames:
/// `expected position from the host timestamp - frames actually produced`.
/// Small errors (device clock vs. host clock drift, typically < 200 ppm) are absorbed
/// by duplicating or dropping a single sample per record once the smoothed error
/// exceeds half a millisecond. Large jumps (dropouts, device hiccups) are corrected at
/// once by inserting silence or discarding audio; very large jumps start a new run.
struct DriftCorrector: Sendable {
    enum Decision: Equatable, Sendable {
        case none
        case duplicateSample
        case dropSample
        /// Insert this many frames of silence before the record.
        case insertSilence(Int)
        /// Discard this many frames from the start of the record.
        case discard(Int)
        /// The jump is too large to bridge: begin a new run at this record.
        case restart
    }

    var tolerance: Double = 24            // 0.5 ms @ 48 kHz
    var gapThreshold: Double = 2_400      // 50 ms
    var maximumFill: Double = 5 * 48_000  // 5 s of silence at most
    var smoothing: Double = 0.05

    private(set) var smoothedError: Double = 0
    private var primed = false

    mutating func reset() {
        smoothedError = 0
        primed = false
    }

    mutating func evaluate(error: Double, recordFrames: Int) -> Decision {
        if abs(error) >= gapThreshold {
            smoothedError = 0
            primed = false
            if error > maximumFill || error < -maximumFill {
                return .restart
            }
            if error > 0 {
                return .insertSilence(Int(error.rounded()))
            }
            let frames = Int((-error).rounded())
            return .discard(frames)
        }
        if !primed {
            smoothedError = error
            primed = true
        } else {
            smoothedError += smoothing * (error - smoothedError)
        }
        guard recordFrames > 1 else { return .none }
        if smoothedError > tolerance {
            smoothedError -= 1
            return .duplicateSample
        }
        if smoothedError < -tolerance {
            smoothedError += 1
            return .dropSample
        }
        return .none
    }
}
