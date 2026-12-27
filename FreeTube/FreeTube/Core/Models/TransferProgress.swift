import Foundation

/// Never turn an unknown size into a fake 0%. Prefer actual bytes, then the
/// extractor's estimate, then completed fragments.
nonisolated enum TransferProgress {
    static func fraction(received: Int64?, total: Int64?, estimate: Int64? = nil,
                         fragmentIndex: Int64? = nil, fragmentCount: Int64? = nil) -> Double? {
        if let received, received >= 0 {
            if let total, total > 0 { return min(1, Double(received) / Double(total)) }
            if let estimate, estimate > 0 { return min(1, Double(received) / Double(estimate)) }
        }
        if let fragmentIndex, fragmentIndex >= 0, let fragmentCount, fragmentCount > 0 {
            return min(1, Double(fragmentIndex) / Double(fragmentCount))
        }
        return nil
    }

    /// FFmpeg's machine-readable out_time_us and legacy out_time_ms are both
    /// microseconds. Only consume complete lines from the live report.
    static func ffmpegFraction(report: String, duration: Double) -> Double? {
        guard duration.isFinite, duration > 0 else { return nil }
        let lines = report.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        for line in lines.reversed() {
            let pair = line.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0] == "out_time_us" || pair[0] == "out_time_ms",
                  let time = Double(pair[1]), time.isFinite, time >= 0 else { continue }
            return min(1, time / 1_000_000 / duration)
        }
        return nil
    }
}

nonisolated struct ExtractorProgress: Sendable {
    let status: String
    let fraction: Double?
    let track: String
}

/// A transfer's estimated combined progress. Known file sizes weight each
/// track; otherwise each track contributes equally. Synchronizes concurrent
/// audio/video callbacks and limits UI updates to five per second.
nonisolated final class TransferProgressMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let weights: [String: Double]
    private let publish: @Sendable (Double) -> Void
    private var values: [String: Double] = [:]
    private var lastPublished: ContinuousClock.Instant?
    private var latest: Double = 0

    init(weights: [String: Double], publish: @escaping @Sendable (Double) -> Void) {
        self.weights = weights
        self.publish = publish
    }

    func report(track: String, fraction: Double?) {
        guard let fraction, fraction.isFinite, weights[track] != nil else { return }
        lock.lock()
        defer { lock.unlock() }
        let value = max(0, min(1, fraction))
        values[track] = max(values[track] ?? 0, value)
        let denominator = weights.values.reduce(0, +)
        guard denominator > 0 else { return }
        let combined = weights.reduce(0.0) { $0 + $1.value * (values[$1.key] ?? 0) } / denominator
        latest = max(latest, min(0.99, combined))
        let now = ContinuousClock.now
        if value < 1, let lastPublished, now - lastPublished < .milliseconds(200) { return }
        lastPublished = now
        publish(latest)
    }
}
