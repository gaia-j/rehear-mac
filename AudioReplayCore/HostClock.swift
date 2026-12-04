import Darwin

/// Conversions for the monotonic mach host clock shared by every source.
///
/// Both Core Audio (`AudioTimeStamp.mHostTime`) and AVAudioEngine (`AVAudioTime.hostTime`)
/// report timestamps on this clock, so it is the common time base used to align sources.
struct HostClock: Sendable, Equatable {
    let numer: UInt64
    let denom: UInt64

    static let system: HostClock = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return HostClock(numer: UInt64(info.numer), denom: UInt64(info.denom))
    }()

    /// A clock whose ticks are nanoseconds; used by unit tests.
    static let nanoseconds = HostClock(numer: 1, denom: 1)

    var now: UInt64 { mach_absolute_time() }

    func seconds(fromTicks ticks: Int64) -> Double {
        Double(ticks) * Double(numer) / Double(denom) / 1_000_000_000
    }

    func ticks(fromSeconds seconds: Double) -> Int64 {
        Int64((seconds * 1_000_000_000 * Double(denom) / Double(numer)).rounded())
    }

    /// Signed difference `a - b` in seconds.
    func interval(_ a: UInt64, _ b: UInt64) -> Double {
        if a >= b {
            return seconds(fromTicks: Int64(clamping: a - b))
        } else {
            return -seconds(fromTicks: Int64(clamping: b - a))
        }
    }

    func adding(seconds: Double, to host: UInt64) -> UInt64 {
        let delta = ticks(fromSeconds: seconds)
        if delta >= 0 {
            return host &+ UInt64(delta)
        }
        let magnitude = UInt64(-delta)
        return host > magnitude ? host - magnitude : 0
    }
}
