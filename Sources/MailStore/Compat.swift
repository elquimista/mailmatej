import Foundation
import os

/// Fast lock box backed by `os_unfair_lock` (macOS 10.12+), replacing macOS 15 `Synchronization.Mutex`
/// and macOS 13 `OSAllocatedUnfairLock` so MailMateJ runs back to macOS 12 Monterey.
public final class Locked<Value>: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var value: Value

    public init(_ initialValue: Value) {
        self.value = initialValue
    }

    @discardableResult
    public func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return try body(&value)
    }
}

/// Lightweight atomic boolean compatible with macOS 12 Monterey (replaces macOS 15 `Synchronization.Atomic<Bool>`).
public final class AtomicBool: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var value: Bool

    public init(_ initialValue: Bool) {
        self.value = initialValue
    }

    public func load() -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return value
    }

    public func store(_ newValue: Bool) {
        os_unfair_lock_lock(&lock)
        value = newValue
        os_unfair_lock_unlock(&lock)
    }

    public func exchange(_ newValue: Bool) -> Bool {
        os_unfair_lock_lock(&lock)
        let previous = value
        value = newValue
        os_unfair_lock_unlock(&lock)
        return previous
    }
}

/// macOS 12-compatible duration type matching `Swift.Duration`'s factories and comparisons.
public struct CompatDuration: Sendable, Hashable, Comparable {
    public let nanoseconds: Int64

    public init(nanoseconds: Int64) {
        self.nanoseconds = nanoseconds
    }

    public init(nanoseconds: UInt64) {
        self.nanoseconds = Int64(clamping: nanoseconds)
    }

    public var totalSeconds: Double { Double(nanoseconds) / 1_000_000_000.0 }

    public var components: (seconds: Int64, attoseconds: Int64) {
        (nanoseconds / 1_000_000_000, (nanoseconds % 1_000_000_000) * 1_000_000_000)
    }

    public static let zero = CompatDuration(nanoseconds: Int64(0))

    public static func seconds(_ s: Int) -> CompatDuration {
        CompatDuration(nanoseconds: Int64(s) * 1_000_000_000)
    }

    public static func seconds(_ s: Double) -> CompatDuration {
        CompatDuration(nanoseconds: Int64(s * 1_000_000_000.0))
    }

    public static func milliseconds(_ ms: Int) -> CompatDuration {
        CompatDuration(nanoseconds: Int64(ms) * 1_000_000)
    }

    public static func milliseconds(_ ms: Double) -> CompatDuration {
        CompatDuration(nanoseconds: Int64(ms * 1_000_000.0))
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.nanoseconds < rhs.nanoseconds }

    public static func + (lhs: Self, rhs: Self) -> Self {
        CompatDuration(nanoseconds: lhs.nanoseconds &+ rhs.nanoseconds)
    }

    public static func - (lhs: Self, rhs: Self) -> Self {
        CompatDuration(nanoseconds: lhs.nanoseconds &- rhs.nanoseconds)
    }

    public static prefix func - (value: Self) -> Self {
        CompatDuration(nanoseconds: 0 &- value.nanoseconds)
    }
}

/// macOS 12-compatible monotonic clock matching `ContinuousClock`'s API surface.
public struct MonotonicClock: Sendable {
    public struct Instant: Sendable, Hashable, Comparable {
        public let nanoseconds: Int64

        public init(nanoseconds: Int64) {
            self.nanoseconds = nanoseconds
        }

        public static var now: Instant {
            Instant(nanoseconds: Int64(clamping: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)))
        }

        public func duration(to other: Instant) -> CompatDuration {
            CompatDuration(nanoseconds: other.nanoseconds &- nanoseconds)
        }

        public static func + (lhs: Instant, rhs: CompatDuration) -> Instant {
            Instant(nanoseconds: lhs.nanoseconds &+ rhs.nanoseconds)
        }

        public static func - (lhs: Instant, rhs: CompatDuration) -> Instant {
            Instant(nanoseconds: lhs.nanoseconds &- rhs.nanoseconds)
        }

        public static func - (lhs: Instant, rhs: Instant) -> CompatDuration {
            rhs.duration(to: lhs)
        }

        public static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.nanoseconds < rhs.nanoseconds
        }
    }

    public init() {}

    public static var now: Instant { Instant.now }
    public var now: Instant { Instant.now }
}

public extension Task where Success == Never, Failure == Never {
    /// macOS 12-compatible replacement for `Task.sleep(for: Duration)`.
    static func mmjSleep(for duration: CompatDuration) async throws {
        try await Task.sleep(nanoseconds: UInt64(max(0, duration.nanoseconds)))
    }
}
