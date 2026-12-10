import Foundation

/// Polls every `interval` microseconds (default 10 ms) until the condition holds or the time is up. True if it held.
func waitUntil(_ seconds: Double, interval: useconds_t = 10_000, _ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: seconds)
    while Date() < deadline {
        if condition() { return true }
        usleep(interval)
    }
    return condition()
}
