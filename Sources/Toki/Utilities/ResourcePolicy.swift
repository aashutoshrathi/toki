import Foundation

// Pure decision logic for keeping an always-running menu-bar app cheap at
// idle. Kept separate from the timers and caches that use it so the trade-offs
// are testable without a run loop or a filesystem.

/// How much slack a repeating background timer may take so macOS can coalesce
/// its wakeup with other work instead of waking the CPU for Toki alone.
///
/// The slack is a fraction of the interval, capped, because the cost of being
/// late scales with the interval: a minute of slack on a five-minute quota
/// refresh is invisible, while the same slack on the 15-second agent scan
/// would delay a waiting-agent notification the user is meant to act on.
/// Detection intervals themselves are unchanged; tolerance only lets the
/// system fire a tick slightly late when it can batch the wakeup.
enum TimerCoalescing {
    static func tolerance(forInterval interval: TimeInterval) -> TimeInterval {
        guard interval > 0 else { return 0 }
        if interval <= 15 { return 1 }
        if interval <= 60 { return 5 }
        return min(60, interval / 10)
    }
}

/// Which entries a size-bounded cache should drop once it passes the limit:
/// oldest-modified first, down to a low-water mark below the limit. The
/// hysteresis matters because eviction sorts the whole cache: stopping
/// exactly at the limit would re-sort on every subsequent insert into a
/// folder with more files than the limit, while dropping a batch at once
/// amortises that to one sort per batch of new entries. The entry that was
/// just written is never evicted, even if its timestamp is the oldest (a
/// cache insert for an old file, such as a historical session being re-read,
/// must not evict itself). Callers guard on count before building the
/// entries array, so an under-limit cache pays nothing per insert.
enum BoundedCachePolicy {
    /// How far below the limit an eviction pass drops the cache: an eighth
    /// of the limit, capped at 64, and only for limits large enough that a
    /// batch is worth more than the headroom it gives up.
    static func lowWaterMark(limit: Int) -> Int {
        guard limit >= 64 else { return limit }
        return limit - min(64, limit / 8)
    }

    static func keysToEvict<Key: Hashable>(
        entries: [(key: Key, modified: Date?)],
        limit: Int,
        keeping keptKey: Key? = nil
    ) -> [Key] {
        guard limit >= 0, entries.count > limit else { return [] }
        let target = lowWaterMark(limit: limit)
        let oldestFirst = entries.sorted {
            ($0.modified ?? .distantPast) < ($1.modified ?? .distantPast)
        }
        var evict: [Key] = []
        var remaining = entries.count
        for entry in oldestFirst {
            guard remaining > target else { break }
            if entry.key == keptKey { continue }
            evict.append(entry.key)
            remaining -= 1
        }
        return evict
    }
}

/// Whether a snapshot payload needs sending to the Remote Control companion.
///
/// The companion expires snapshots after 90 seconds, so an unchanged payload
/// still has to be re-sent periodically as a heartbeat. But agent scans
/// republish on every tick (runtime and memory readings always move) while
/// the payload the phone receives excludes both, so most publishes encode
/// and write bytes identical to the previous send. Skipping those, while
/// re-sending anything unchanged at least every `resendAfter`, keeps the
/// expiry contract with far fewer encodes and pipe writes.
enum SnapshotSendPolicy {
    static let resendAfter: TimeInterval = 20

    static func shouldSend(
        lastSent: Data?,
        lastSentAt: Date?,
        newData: Data,
        now: Date
    ) -> Bool {
        guard let lastSent, let lastSentAt, lastSent == newData else { return true }
        return now.timeIntervalSince(lastSentAt) >= resendAfter
    }
}

/// Newest-first ordering for the append-only event and history arrays.
///
/// Both are appended in chronological order and pruned from the front, so the
/// common case is already sorted ascending and a reverse is the whole job.
/// Sorting on every publish (each recorded event, each refresh) paid
/// O(n log n) comparisons and a fresh array to rediscover that. Anything not
/// already monotonic (a state file written by another version) still sorts.
enum NewestFirst {
    static func sorted<Element>(
        _ elements: [Element],
        by timestamp: (Element) -> Date
    ) -> [Element] {
        guard elements.count > 1 else { return elements }
        var ascending = true
        var descending = true
        for index in 1..<elements.count {
            let previous = timestamp(elements[index - 1])
            let current = timestamp(elements[index])
            if current < previous { ascending = false }
            if current > previous { descending = false }
            if !ascending && !descending { break }
        }
        if descending { return elements }
        if ascending {
            // Reverse equal-timestamp groups as units, preserving insertion
            // order inside each group: the stable sort this replaces kept
            // same-timestamp entries in their original relative order, and a
            // plain reverse would flip them.
            var result: [Element] = []
            result.reserveCapacity(elements.count)
            var groupEnd = elements.count
            while groupEnd > 0 {
                var groupStart = groupEnd - 1
                while groupStart > 0,
                      timestamp(elements[groupStart - 1]) == timestamp(elements[groupEnd - 1]) {
                    groupStart -= 1
                }
                result.append(contentsOf: elements[groupStart..<groupEnd])
                groupEnd = groupStart
            }
            return result
        }
        return elements.sorted { timestamp($0) > timestamp($1) }
    }
}
