import Foundation

/// Timestamp lookups for hover, drag, and arrow-key inspection. Chart histories are
/// chronological, so every lookup is a binary search rather than a scan per pointer move.
enum ChartInspection {
    static func timestamp(fraction: Double, in timeline: TimelineWindow) -> TimeInterval? {
        guard fraction.isFinite else { return nil }
        return timeline.start + min(max(fraction, 0), 1) * timeline.duration
    }

    /// Only select within a continuous run. A cursor in an unrecorded interval
    /// must not borrow an old measurement from either side of the gap.
    static func sample<S: TimelineSample>(at timestamp: TimeInterval, samples: [S],
                                          timeline: TimelineWindow, gapThreshold: TimeInterval) -> S? {
        guard timestamp.isFinite, timeline.contains(timestamp) else { return nil }
        let index = insertionIndex(of: timestamp, in: samples)
        guard index < samples.count else { return nil }
        let next = samples[index]
        if next.timestamp == timestamp { return next }
        guard index > 0 else { return nil }
        let previous = samples[index - 1]
        // The neighbors bracket the cursor; it sits inside a run only when they
        // are both visible and the run never broke between them.
        guard timeline.contains(previous.timestamp), timeline.contains(next.timestamp),
              next.timestamp - previous.timestamp <= gapThreshold,
              next.sessionID == previous.sessionID else { return nil }
        // Ties keep the earlier sample.
        return next.timestamp - timestamp < timestamp - previous.timestamp ? next : previous
    }

    /// The closest sample in time, ties keeping the earlier one.
    static func nearest<S: TimelineSample>(to timestamp: TimeInterval, in samples: [S]) -> S? {
        let index = insertionIndex(of: timestamp, in: samples)
        guard index > 0 else { return samples.first }
        guard index < samples.count else { return samples.last }
        let previous = samples[index - 1]
        let next = samples[index]
        return next.timestamp - timestamp < timestamp - previous.timestamp ? next : previous
    }

    /// The first index whose timestamp is at or after `timestamp`.
    static func insertionIndex<S: TimelineSample>(of timestamp: TimeInterval, in samples: [S]) -> Int {
        var low = 0
        var high = samples.count
        while low < high {
            let middle = (low + high) / 2
            if samples[middle].timestamp < timestamp {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }
}
