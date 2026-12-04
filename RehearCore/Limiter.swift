import Foundation

/// Peak limiter used after mixing / applying gain so exports never clip.
///
/// Instant attack (gain drops immediately to keep the peak under `ceiling`) and an
/// exponential release. A final hard clamp guarantees |x| <= 1 even for NaN-free
/// pathological input.
struct Limiter: Sendable {
    var ceiling: Float = 0.891   // -1 dBFS
    private var gain: Float = 1
    private let releaseCoefficient: Float

    init(ceiling: Float = 0.891, releaseSeconds: Double = 0.15, sampleRate: Double = AudioConstants.sampleRate) {
        self.ceiling = ceiling
        self.releaseCoefficient = Float(1 - exp(-1 / (releaseSeconds * sampleRate)))
    }

    private(set) var engagedFrames = 0

    /// Processes `planes` (1 or 2 channels) in place.
    mutating func process(_ planes: [UnsafeMutablePointer<Float>], frames: Int) {
        let channels = planes.count
        for i in 0..<frames {
            var peak: Float = 0
            for ch in 0..<channels {
                peak = max(peak, abs(planes[ch][i]))
            }
            let target: Float = peak > ceiling ? ceiling / peak : 1
            if target < gain {
                gain = target
            } else {
                gain += (target - gain) * releaseCoefficient
            }
            if gain < 0.999 { engagedFrames += 1 }
            for ch in 0..<channels {
                let value = planes[ch][i] * gain
                planes[ch][i] = min(1, max(-1, value))
            }
        }
    }
}
