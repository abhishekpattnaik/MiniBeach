import Foundation
import os

/// Local timing and count instrumentation.
///
/// Records durations and counters only. It never sees passwords, typed text,
/// key values, pointer positions or pixels, and nothing leaves the device:
/// the data lives in memory and is shown in the in-app diagnostics screen.
final class Diagnostics: Sendable {
    static let shared = Diagnostics()

    enum Timing: String, CaseIterable, Sendable {
        /// Touch timestamp from UIKit to the event entering the input queue.
        case touchToEnqueue = "Touch to input queue"
        /// Input queue entry to the bytes being handed to the network layer.
        case enqueueToSend = "Input queue to network send"
        /// One framebuffer update: decode, apply and publish the picture.
        case decodeAndApply = "Update decode and apply"
        /// Gap between consecutive updates arriving from the Mac. Its
        /// inverse is the remote update rate, which is a property of the Mac
        /// and the network, not of this iPhone's display.
        case updateInterval = "Interval between Mac updates"
        /// Update applied to the frame containing it being submitted.
        case applyToPresent = "Update applied to presented"
        /// Time spent encoding one presented frame on the CPU.
        case renderEncode = "Frame render (CPU)"
    }

    enum Counter: String, CaseIterable, Sendable {
        case updatesReceived = "Updates received"
        case rectanglesReceived = "Rectangles received"
        case bytesReceived = "Encoded update bytes received"
        case framesPresented = "Frames presented"
        case presentsSkipped = "Presentations coalesced"
        case inputEventsSent = "Input events sent"
        case pointerMovesCoalesced = "Pointer and scroll samples coalesced"
        case inputQueueHighWater = "Input queue high-water mark"
    }

    struct TimingSummary: Sendable {
        let count: Int
        let p50Milliseconds: Double
        let p95Milliseconds: Double
        let maxMilliseconds: Double
    }

    struct Snapshot: Sendable {
        let timings: [Timing: TimingSummary]
        let counters: [Counter: Int]
        let secondsCovered: Double
    }

    /// Keeps the most recent samples per metric so a long session cannot
    /// grow memory, while still giving stable percentiles.
    private struct Ring {
        static let capacity = 2048
        var samples: [UInt64] = []
        var next = 0
        var total = 0

        mutating func add(_ value: UInt64) {
            if samples.count < Self.capacity {
                samples.append(value)
            } else {
                samples[next] = value
                next = (next + 1) % Self.capacity
            }
            total += 1
        }
    }

    private struct State {
        var rings: [Timing: Ring] = [:]
        var counters: [Counter: Int] = [:]
        var since = DispatchTime.now().uptimeNanoseconds
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// A monotonic timestamp in nanoseconds, comparable with
    /// `UITouch.timestamp` converted by `nanoseconds(fromSystemUptime:)`.
    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// `UITouch.timestamp` and `CADisplayLink` timestamps are seconds of
    /// system uptime, the same clock as `DispatchTime`.
    static func nanoseconds(fromSystemUptime seconds: TimeInterval) -> UInt64 {
        UInt64(max(seconds, 0) * 1_000_000_000)
    }

    func record(_ timing: Timing, from start: UInt64, to end: UInt64 = Diagnostics.now()) {
        guard end >= start else { return }
        state.withLock { $0.rings[timing, default: Ring()].add(end - start) }
    }

    func add(_ counter: Counter, _ amount: Int = 1) {
        state.withLock { $0.counters[counter, default: 0] += amount }
    }

    func noteMaximum(_ counter: Counter, _ value: Int) {
        state.withLock { $0.counters[counter] = max($0.counters[counter, default: 0], value) }
    }

    func reset() {
        state.withLock { $0 = State() }
    }

    func snapshot() -> Snapshot {
        let copy = state.withLock { $0 }
        var timings: [Timing: TimingSummary] = [:]
        for (timing, ring) in copy.rings where !ring.samples.isEmpty {
            let sorted = ring.samples.sorted()
            timings[timing] = TimingSummary(
                count: ring.total,
                p50Milliseconds: Self.percentile(sorted, 0.50),
                p95Milliseconds: Self.percentile(sorted, 0.95),
                maxMilliseconds: Double(sorted[sorted.count - 1]) / 1_000_000)
        }
        let seconds = Double(Diagnostics.now() - copy.since) / 1_000_000_000
        return Snapshot(timings: timings, counters: copy.counters, secondsCovered: seconds)
    }

    /// Nearest-rank percentile over sorted nanosecond samples, in milliseconds.
    static func percentile(_ sorted: [UInt64], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((fraction * Double(sorted.count)).rounded(.up))
        let index = min(max(rank - 1, 0), sorted.count - 1)
        return Double(sorted[index]) / 1_000_000
    }
}
