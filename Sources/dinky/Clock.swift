import Foundation

// Clocks for timing and log lines.

/// Nanoseconds since boot, not counting sleep.
func uptime() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

/// The time of day to the millisecond, to prefix log lines whose timing matters.
func stamp() -> String {
    var ts = timespec()
    clock_gettime(CLOCK_REALTIME, &ts)
    var local = tm()
    localtime_r(&ts.tv_sec, &local)
    let h = Int(local.tm_hour), m = Int(local.tm_min), s = Int(local.tm_sec)
    let ms = Int(ts.tv_nsec / 1_000_000)
    let bytes: [UInt8] = [
        48 &+ UInt8(h / 10), 48 &+ UInt8(h % 10), 58,
        48 &+ UInt8(m / 10), 48 &+ UInt8(m % 10), 58,
        48 &+ UInt8(s / 10), 48 &+ UInt8(s % 10), 46,
        48 &+ UInt8(ms / 100), 48 &+ UInt8((ms / 10) % 10), 48 &+ UInt8(ms % 10),
    ]
    return String(decoding: bytes, as: UTF8.self)
}
