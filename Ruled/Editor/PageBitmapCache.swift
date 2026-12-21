import Foundation
import os

/// A thread-safe least-recently-used cache of page bitmaps, limited by bytes
/// rather than by count, so one 3× page (27 MB) and one 1× page (3 MB) are
/// not treated alike.
///
/// The limit follows the memory the system still lets the app use
/// (`os_proc_available_memory()`), so the cache shrinks on its own when the
/// rest of the app is busy (an export, a big import) instead of pushing the
/// app towards a jetsam kill.
///
/// Bitmaps on screen are *pinned*: never evicted and not counted against the
/// limit (layers hold them anyway, so dropping them frees nothing). Without
/// that, a limit smaller than what is on screen made the view render the same
/// bitmap over and over: rendered, evicted before it was shown, wanted again.
final class PageBitmapCache<Value: AnyObject> {
    private struct Entry {
        let value: Value
        let cost: Int
        var lastUse: UInt64
    }

    private var entries: [String: Entry] = [:]
    private var totalCost = 0
    private var clock: UInt64 = 0
    private let lock = NSLock()
    private var ceiling: Int
    private let initialCeiling: Int
    private var lastShrink: TimeInterval = -.infinity
    private var pinned: Set<String> = []

    /// A ceiling halved by a memory warning comes back after this long without one.
    static var shrinkRecovery: TimeInterval { 60 }

    /// - Parameter ceiling: most bytes the cache may ever hold (besides pinned
    ///   bitmaps); the live limit can be lower when the app has little memory left.
    init(ceiling: Int = PageBitmapCache.defaultCeiling()) {
        self.ceiling = ceiling
        self.initialCeiling = ceiling
    }

    /// Bytes of unpinned bitmaps the cache may hold right now.
    var limit: Int {
        lock.lock(); defer { lock.unlock() }
        return currentLimit()
    }

    /// Marks the bitmaps on screen (see the type's description).
    func setPinned(_ keys: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        pinned = keys
    }

    /// Bytes currently held.
    var cost: Int {
        lock.lock(); defer { lock.unlock() }
        return totalCost
    }

    /// Bytes of the pinned bitmaps held.
    var pinnedCost: Int {
        lock.lock(); defer { lock.unlock() }
        return pinned.reduce(0) { $0 + (entries[$1]?.cost ?? 0) }
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }

    /// Returns the value and marks it as recently used.
    func object(forKey key: String) -> Value? {
        lock.lock(); defer { lock.unlock() }
        guard var entry = entries[key] else { return nil }
        clock &+= 1
        entry.lastUse = clock
        entries[key] = entry
        return entry.value
    }

    /// Returns the value without changing its place in the eviction order.
    func peek(_ key: String) -> Value? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]?.value
    }

    func contains(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[key] != nil
    }

    func setObject(_ value: Value, forKey key: String, cost: Int) {
        lock.lock(); defer { lock.unlock() }
        if let old = entries.removeValue(forKey: key) { totalCost -= old.cost }
        clock &+= 1
        entries[key] = Entry(value: value, cost: cost, lastUse: clock)
        totalCost += cost
        // Keep the newcomer even if it alone is over the limit: it was
        // rendered to be shown, and is pinned once it is.
        evict(toFit: currentLimit(), sparing: key)
    }

    func removeObject(forKey key: String) {
        lock.lock(); defer { lock.unlock() }
        if let old = entries.removeValue(forKey: key) { totalCost -= old.cost }
    }

    /// Removes every entry whose key passes `shouldRemove`, pinned or not.
    func removeObjects(where shouldRemove: (String) -> Bool) {
        lock.lock(); defer { lock.unlock() }
        for (key, entry) in entries where shouldRemove(key) {
            entries.removeValue(forKey: key)
            totalCost -= entry.cost
        }
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
        totalCost = 0
    }

    /// Drops least-recently-used unpinned entries until at most `bytes` of
    /// unpinned bitmaps remain.
    func trim(toCost bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        evict(toFit: bytes)
    }

    /// Drops every unpinned bitmap and halves the ceiling (never below
    /// `floor`) for a minute: what to do on a memory warning.
    func purgeAndShrink(floor: Int = PageBitmapCache.megabytes(32)) {
        lock.lock(); defer { lock.unlock() }
        evict(toFit: 0)
        ceiling = max(floor, ceiling / 2)
        lastShrink = ProcessInfo.processInfo.systemUptime
    }

    // MARK: Private (lock held)

    private func currentLimit() -> Int {
        if ceiling < initialCeiling, ProcessInfo.processInfo.systemUptime - lastShrink > Self.shrinkRecovery {
            ceiling = initialCeiling
        }
        let available = Int(clamping: os_proc_available_memory())
        // 0 means "unknown" (the simulator, Mac Catalyst): use the ceiling alone.
        guard available > 0 else { return ceiling }
        // Never take more than an eighth of what is left, but always keep a few pages.
        return min(ceiling, max(Self.megabytes(24), available / 8))
    }

    private func evict(toFit limit: Int, sparing spared: String? = nil) {
        let pinnedCost = pinned.reduce(0) { $0 + (entries[$1]?.cost ?? 0) }
        while totalCost - pinnedCost > limit {
            let candidates = entries.filter { !pinned.contains($0.key) && $0.key != spared }
            guard let oldest = candidates.min(by: { $0.value.lastUse < $1.value.lastUse }) else { break }
            entries.removeValue(forKey: oldest.key)
            totalCost -= oldest.value.cost
        }
    }

    // MARK: Budget

    static func megabytes(_ n: Int) -> Int { n * 1024 * 1024 }

    /// About a tenth of the memory the app may still use, between 48 and 128 MB:
    /// 10 pages at 2× or 4 at 3× on an iPad mini, never more on bigger iPads
    /// (more pages than that are never on screen or one swipe away).
    static func defaultCeiling() -> Int {
        let available = Int(clamping: os_proc_available_memory())
        let basis = available > 0
            ? available / 10
            : Int(clamping: ProcessInfo.processInfo.physicalMemory / 40)
        return min(max(basis, megabytes(48)), megabytes(128))
    }
}
