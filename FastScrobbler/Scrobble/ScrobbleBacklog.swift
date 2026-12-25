import Foundation
import OSLog

actor ScrobbleBacklog {
    enum Origin: String, Codable, Sendable {
        case live
        case playbackHistory
        case recentlyPlayed
        case manual

        static func scrobbleLogSource(for origin: Origin?) -> ScrobbleLogStore.Source {
            switch origin {
            case .playbackHistory:
                return .playbackHistory
            case .recentlyPlayed:
                return .recentlyPlayed
            case .manual:
                return .manual
            case .live, .none:
                return .backlog
            }
        }
    }

    struct Item: Codable, Hashable, Sendable {
        var id: UUID
        var track: Track
        var startTimestamp: Int
        var origin: Origin?
        var wasAppleMusicFavorite: Bool?
        var queuedAt: Date
        var attemptCount: Int
        var lastAttemptAt: Date?
    }

    struct FlushResult: Sendable {
        struct SentItem: Sendable, Hashable {
            var track: Track
            var startTimestamp: Int
            var scrobbledAt: Date
            var origin: Origin?
            var lovedOnLastFM: Bool
        }

        var sentCount: Int
        var skippedCount: Int
        var remainingCount: Int
        var sentItems: [SentItem]
    }

    struct CleanupResult: Sendable, Equatable {
        var removedTooOldCount: Int
        var removedTooManyFailedAttemptsCount: Int
        var removedTooManyItemsCount: Int
        var remainingCount: Int

        var removedCount: Int {
            removedTooOldCount + removedTooManyFailedAttemptsCount + removedTooManyItemsCount
        }
    }

    static let shared = ScrobbleBacklog()

    private enum CleanupLimits {
        static let maxPendingItems = 1_000
        static let maxItemAge: TimeInterval = 14 * 24 * 60 * 60
        static let maxAttemptCount = 10
    }

    private struct PersistedTrack: Codable {
        var artist: String
        var title: String
        var album: String?
        var albumArtist: String?
        var durationSeconds: TimeInterval?
        var usesFallbackDuration: Bool?
        var persistentID: UInt64?
        var playbackStoreID: String?
        var isCompilation: Bool?

        private enum CodingKeys: String, CodingKey {
            case artist = "a"
            case title = "t"
            case album = "al"
            case albumArtist = "aa"
            case durationSeconds = "d"
            case usesFallbackDuration = "uf"
            case persistentID = "p"
            case playbackStoreID = "ps"
            case isCompilation = "ic"
        }

        init(track: Track) {
            artist = track.artist
            title = track.title
            album = track.album
            albumArtist = track.albumArtist
            durationSeconds = track.durationSeconds
            usesFallbackDuration = track.usesFallbackDuration
            persistentID = track.persistentID
            playbackStoreID = track.playbackStoreID
            isCompilation = track.isCompilation
        }

        var track: Track {
            Track(
                artist: artist,
                title: title,
                album: album,
                albumArtist: albumArtist,
                durationSeconds: durationSeconds,
                usesFallbackDuration: usesFallbackDuration,
                persistentID: persistentID,
                playbackStoreID: playbackStoreID,
                isCompilation: isCompilation
            )
        }
    }

    private struct PersistedItem: Codable {
        var id: UUID
        var track: PersistedTrack
        var startTimestamp: Int
        var origin: Origin?
        var wasAppleMusicFavorite: Bool?
        var queuedAt: Date
        var attemptCount: Int
        var lastAttemptAt: Date?

        private enum CodingKeys: String, CodingKey {
            case id = "i"
            case track = "t"
            case startTimestamp = "s"
            case origin = "o"
            case wasAppleMusicFavorite = "f"
            case queuedAt = "q"
            case attemptCount = "a"
            case lastAttemptAt = "l"
        }

        init(item: Item) {
            id = item.id
            track = PersistedTrack(track: item.track)
            startTimestamp = item.startTimestamp
            origin = item.origin
            wasAppleMusicFavorite = item.wasAppleMusicFavorite
            queuedAt = item.queuedAt
            attemptCount = item.attemptCount
            lastAttemptAt = item.lastAttemptAt
        }

        var item: Item {
            Item(
                id: id,
                track: track.track,
                startTimestamp: startTimestamp,
                origin: origin,
                wasAppleMusicFavorite: wasAppleMusicFavorite,
                queuedAt: queuedAt,
                attemptCount: attemptCount,
                lastAttemptAt: lastAttemptAt
            )
        }
    }

    private let logger = Logger(subsystem: "FastScrobbler", category: "ScrobbleBacklog")
    private var isLoaded = false
    private var hasUnreadableStorage = false
    private var isFlushing = false
    private var items: [Item] = []

    private init() {}

    func pendingCount() async -> Int {
        await loadIfNeeded()
        return items.count
    }

    func syncedItemsSnapshot() async -> [Item] {
        await loadIfNeeded()
        return items
    }

    func storageSizeBytes() async -> Int64 {
        let urls = [sharedFileURL(), legacyFileURL()].compactMap { $0 }
        var seenPaths = Set<String>()
        var total: Int64 = 0

        for url in urls {
            guard seenPaths.insert(url.path).inserted else { continue }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? NSNumber else {
                continue
            }
            total += size.int64Value
        }

        return total
    }

    @discardableResult
    func cleanupNow() async -> CleanupResult {
        await loadIfNeeded()
        let result = pruneItems(now: Date())
        if result.removedCount > 0 {
            logCleanup(result)
        }
        await save(pruneBeforeWrite: false)
        return result
    }

    func clearAll() async {
        await loadIfNeeded()
        hasUnreadableStorage = false
        guard !items.isEmpty else {
            await save(pruneBeforeWrite: false)
            return
        }
        items = []
        await save(pruneBeforeWrite: false)
    }

    func enqueue(
        track: Track,
        startTimestamp: Int,
        origin: Origin? = nil,
        wasAppleMusicFavorite: Bool? = nil,
        allowExactDuplicates: Bool = false
    ) async {
        await loadIfNeeded()
        _ = pruneItems(now: Date())

        let allowsOriginExactDuplicates = origin == .playbackHistory

        if !allowExactDuplicates,
           !allowsOriginExactDuplicates,
           items.contains(where: { $0.startTimestamp == startTimestamp && $0.track.dedupeKey == track.dedupeKey })
        {
            return
        }

        items.append(
            Item(
                id: UUID(),
                track: track,
                startTimestamp: startTimestamp,
                origin: origin,
                wasAppleMusicFavorite: wasAppleMusicFavorite,
                queuedAt: Date(),
                attemptCount: 0,
                lastAttemptAt: nil
            )
        )
        await save()
    }

    func isMostRecentScrobble(dedupeKey: String) async -> Bool {
        await loadIfNeeded()
        return items.max(by: { $0.startTimestamp < $1.startTimestamp })?.track.dedupeKey == dedupeKey
    }

    func containsSimilar(track: Track, around startTimestamp: Int, toleranceSeconds: Int) async -> Bool {
        await loadIfNeeded()
        let tol = max(0, toleranceSeconds)
        return items.contains(where: {
            $0.track.dedupeKey == track.dedupeKey && abs($0.startTimestamp - startTimestamp) <= tol
        })
    }

    func mostSimilar(track: Track, around startTimestamp: Int, toleranceSeconds: Int) async -> Item? {
        await loadIfNeeded()
        let tol = max(0, toleranceSeconds)
        return items
            .filter { $0.track.dedupeKey == track.dedupeKey && abs($0.startTimestamp - startTimestamp) <= tol }
            .min(by: { abs($0.startTimestamp - startTimestamp) < abs($1.startTimestamp - startTimestamp) })
    }

    func recoveryDuplicateMatch(
        track: Track,
        startTimestamp: Int,
        playedAt: Date,
        exactStartToleranceSeconds: Int = RecoveryDuplicateMatcher.balancedExactStartToleranceSeconds,
        playedAtToleranceSeconds: Int = RecoveryDuplicateMatcher.balancedPlayedAtToleranceSeconds,
        weakStartToleranceSeconds: Int
    ) async -> RecoveryDuplicateMatch<Item>? {
        await loadIfNeeded()
        let candidatePlayedAtTimestamp = Int(playedAt.timeIntervalSince1970.rounded(.down))
        var bestItem: Item?
        var bestEvaluation: RecoveryDuplicateMatcher.Evaluation?

        for item in items {
            let evaluation = RecoveryDuplicateMatcher.evaluate(
                storedTrack: item.track,
                storedStartTimestamp: item.startTimestamp,
                storedSource: recoveryDuplicateStoredSource(for: item.origin),
                candidateTrack: track,
                candidateStartTimestamp: startTimestamp,
                candidatePlayedAtTimestamp: candidatePlayedAtTimestamp,
                exactStartToleranceSeconds: exactStartToleranceSeconds,
                playedAtToleranceSeconds: playedAtToleranceSeconds,
                weakStartToleranceSeconds: weakStartToleranceSeconds
            )
            guard evaluation.level != .none else { continue }
            if RecoveryDuplicateMatcher.isPreferred(evaluation, over: bestEvaluation) {
                bestItem = item
                bestEvaluation = evaluation
            }
        }

        guard let bestItem, let bestEvaluation else { return nil }
        return RecoveryDuplicateMatch(level: bestEvaluation.level, matched: bestItem)
    }

    func containsPlaybackHistoryMatch(track: Track, playedAt: Date, endTimestampToleranceSeconds: Int) async -> Bool {
        await loadIfNeeded()
        let playedAtTimestamp = Int(playedAt.timeIntervalSince1970.rounded(.down))
        let tol = max(0, endTimestampToleranceSeconds)

        return items.contains(where: { item in
            let evaluation = RecoveryDuplicateMatcher.evaluate(
                storedTrack: item.track,
                storedStartTimestamp: item.startTimestamp,
                storedSource: recoveryDuplicateStoredSource(for: item.origin),
                candidateTrack: track,
                candidateStartTimestamp: playedAtTimestamp,
                candidatePlayedAtTimestamp: playedAtTimestamp,
                exactStartToleranceSeconds: 0,
                playedAtToleranceSeconds: tol,
                weakStartToleranceSeconds: 0
            )
            return evaluation.level == .strongDuplicate
        })
    }

    func playbackHistoryImportMatchCount(
        track: Track,
        startTimestamp: Int,
        playedAt: Date,
        exactTimestampToleranceSeconds: Int,
        endTimestampToleranceSeconds: Int
    ) async -> Int {
        await loadIfNeeded()
        let playedAtTimestamp = Int(playedAt.timeIntervalSince1970.rounded(.down))
        let exactTol = max(0, exactTimestampToleranceSeconds)
        let endTol = max(0, endTimestampToleranceSeconds)

        return items.filter { item in
            matchesPlaybackHistoryImport(
                item: item,
                track: track,
                startTimestamp: startTimestamp,
                playedAtTimestamp: playedAtTimestamp,
                exactTimestampToleranceSeconds: exactTol,
                endTimestampToleranceSeconds: endTol
            )
        }.count
    }

    @discardableResult
    func removeAll(origin targetOrigin: Origin) async -> Int {
        await loadIfNeeded()

        let originalCount = items.count
        items.removeAll { $0.origin == targetOrigin }
        let removedCount = originalCount - items.count

        if removedCount > 0 {
            await save()
        }

        return removedCount
    }

    func flush(sessionKey: String, maxItems: Int = 25) async -> FlushResult {
        await flush(sessionKey: sessionKey, maxItems: maxItems, ignoreBackoff: false)
    }

    func flush(sessionKey: String, maxItems: Int = 25, ignoreBackoff: Bool) async -> FlushResult {
        await loadIfNeeded()
        guard !isFlushing else {
            logger.debug("flush skipped (already in progress)")
            return FlushResult(sentCount: 0, skippedCount: 0, remainingCount: items.count, sentItems: [])
        }
        guard !items.isEmpty else {
            return FlushResult(sentCount: 0, skippedCount: 0, remainingCount: 0, sentItems: [])
        }

        isFlushing = true
        defer { isFlushing = false }

        let loveOnFavoriteEnabled = ProSettings.loveOnFavoriteEnabled()

        let now = Date()
        var sentCount = 0
        var skippedCount = 0
        var sentItems: [FlushResult.SentItem] = []

        do {
            let client = try LastFMClient()

            items.sort(by: { $0.startTimestamp < $1.startTimestamp })
            var attemptedIDs = Set<UUID>()
            while sentCount < maxItems,
                  let currentIdx = items.firstIndex(where: { !attemptedIDs.contains($0.id) }) {
                var item = items[currentIdx]
                attemptedIDs.insert(item.id)

                if item.startTimestamp <= 0 || item.attemptCount >= 10 {
                    logger.warning("discarding backlog item after \(item.attemptCount, privacy: .public) attempts: \(item.track.artist, privacy: .public) – \(item.track.title, privacy: .public)")
                    items.remove(at: currentIdx)
                    continue
                }

                if !ignoreBackoff, let last = item.lastAttemptAt {
                    // Exponential backoff: 1 min, 2 min, 4 min … up to 60 min, plus ±30s jitter.
                    let baseDelay = min(TimeInterval(60 * (1 << min(item.attemptCount - 1, 6))), 60 * 60)
                    let jitter = TimeInterval(Int.random(in: -30...30))
                    if now.timeIntervalSince(last) < baseDelay + jitter {
                        skippedCount += 1
                        continue
                    }
                }

                do {
                    try await client.scrobble(track: item.track, sessionKey: sessionKey, startTimestamp: item.startTimestamp)
                    var lovedOnLastFM = false
                    if item.wasAppleMusicFavorite == true, loveOnFavoriteEnabled {
                        do {
                            try await client.love(track: item.track, sessionKey: sessionKey)
                            lovedOnLastFM = true
                        } catch {
                            // Keep silent; scrobble succeeded even if loving fails.
                        }
                    }
                    sentItems.append(
                        FlushResult.SentItem(
                            track: item.track,
                            startTimestamp: item.startTimestamp,
                            scrobbledAt: now,
                            origin: item.origin,
                            lovedOnLastFM: lovedOnLastFM
                        )
                    )
                    if let currentIndex = items.firstIndex(where: { $0.id == item.id }) {
                        items.remove(at: currentIndex)
                    }
                    sentCount += 1
                } catch {
                    if let clientError = error as? LastFMClient.ClientError,
                       !clientError.shouldRetryScrobble {
                        logger.warning("discarding non-retryable backlog item: \(error.localizedDescription, privacy: .public)")
                        if let currentIndex = items.firstIndex(where: { $0.id == item.id }) {
                            items.remove(at: currentIndex)
                        }
                    } else {
                        item.attemptCount += 1
                        item.lastAttemptAt = now
                        if let currentIndex = items.firstIndex(where: { $0.id == item.id }) {
                            items[currentIndex] = item
                        }
                    }
                    logger.warning("backlog scrobble failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            logger.warning("failed to init LastFMClient for backlog flush: \(error.localizedDescription, privacy: .public)")
        }

        await save()
        return FlushResult(sentCount: sentCount, skippedCount: skippedCount, remainingCount: items.count, sentItems: sentItems)
    }

    func replaceItemsForSync(_ syncedItems: [Item]) async {
        await loadIfNeeded()
        hasUnreadableStorage = false
        items = Self.mergedSyncedItems(local: [], remote: syncedItems)
        await save()
    }

    static func mergedSyncedItems(local: [Item], remote: [Item]) -> [Item] {
        var mergedByID: [UUID: Item] = [:]

        func mutationDate(for item: Item) -> Date {
            item.lastAttemptAt ?? item.queuedAt
        }

        func shouldReplace(existing: Item, with candidate: Item) -> Bool {
            let existingDate = mutationDate(for: existing)
            let candidateDate = mutationDate(for: candidate)
            if candidateDate != existingDate {
                return candidateDate > existingDate
            }
            if candidate.queuedAt != existing.queuedAt {
                return candidate.queuedAt > existing.queuedAt
            }
            return candidate.startTimestamp > existing.startTimestamp
        }

        for item in local + remote {
            if let existing = mergedByID[item.id] {
                if shouldReplace(existing: existing, with: item) {
                    mergedByID[item.id] = item
                }
            } else {
                mergedByID[item.id] = item
            }
        }

        return mergedByID.values.sorted {
            if $0.startTimestamp == $1.startTimestamp {
                return $0.queuedAt > $1.queuedAt
            }
            return $0.startTimestamp > $1.startTimestamp
        }
    }

    private func loadIfNeeded() async {
        guard !isLoaded else { return }
        isLoaded = true

        if let sharedURL = sharedFileURL() {
            let fm = FileManager.default
            if !fm.fileExists(atPath: sharedURL.path) {
                let legacyURL = legacyFileURL()
                if fm.fileExists(atPath: legacyURL.path) {
                    do {
                        try fm.createDirectory(at: sharedURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil)
                        try fm.moveItem(at: legacyURL, to: sharedURL)
                    } catch {
                        logger.warning("failed to migrate backlog to app group: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }

        let url = fileURL()
        do {
            let data = try Data(contentsOf: url)
            items = try decodeItems(from: data)
            hasUnreadableStorage = false
        } catch {
            if Self.isFileNotFoundError(error) {
                items = []
                hasUnreadableStorage = false
            } else {
                logger.warning("failed to load scrobble backlog: \(error.localizedDescription, privacy: .public)")
                hasUnreadableStorage = true
                return
            }
        }

        let result = pruneItems(now: Date())
        if result.removedCount > 0 {
            logCleanup(result)
            await save(pruneBeforeWrite: false)
        }
    }

    private func save(pruneBeforeWrite: Bool = true) async {
        let url = fileURL()
        if hasUnreadableStorage {
            do {
                let data = try Data(contentsOf: url)
                let diskItems = try decodeItems(from: data)
                items = Self.mergedSyncedItems(local: items, remote: diskItems)
                hasUnreadableStorage = false
            } catch {
                if Self.isFileNotFoundError(error) {
                    hasUnreadableStorage = false
                } else {
                    logger.warning("skipping backlog write because existing file could not be read or decoded: \(error.localizedDescription, privacy: .public)")
                    return
                }
            }
        }
        do {
            if pruneBeforeWrite {
                let result = pruneItems(now: Date())
                if result.removedCount > 0 {
                    logCleanup(result)
                }
            }
            let data = try JSONEncoder().encode(items.map(PersistedItem.init))
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: nil
            )
            try data.write(to: url, options: [.atomic])
            deleteLegacyFileIfRedundant()
            ICloudSyncLocalChangeNotifier.post(.backlog)
        } catch {
            logger.warning("failed to persist backlog: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func isFileNotFoundError(_ error: Error) -> Bool {
        if let cocoaError = error as? CocoaError, cocoaError.code == .fileReadNoSuchFile {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
            return true
        }
        return nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(POSIXErrorCode.ENOENT.rawValue)
    }

    private func pruneItems(now: Date) -> CleanupResult {
        let originalCount = items.count
        let cutoffTimestamp = Int(now.addingTimeInterval(-CleanupLimits.maxItemAge).timeIntervalSince1970.rounded(.down))

        items.removeAll { item in
            item.attemptCount >= CleanupLimits.maxAttemptCount
        }
        let removedTooManyFailedAttemptsCount = originalCount - items.count

        let countAfterFailedAttemptPrune = items.count
        items.removeAll { item in
            item.startTimestamp > 0 && item.startTimestamp < cutoffTimestamp
        }
        let removedTooOldCount = countAfterFailedAttemptPrune - items.count

        var removedTooManyItemsCount = 0
        if items.count > CleanupLimits.maxPendingItems {
            items.sort {
                if $0.startTimestamp == $1.startTimestamp {
                    return $0.queuedAt > $1.queuedAt
                }
                return $0.startTimestamp > $1.startTimestamp
            }
            removedTooManyItemsCount = items.count - CleanupLimits.maxPendingItems
            items.removeLast(removedTooManyItemsCount)
        }

        return CleanupResult(
            removedTooOldCount: removedTooOldCount,
            removedTooManyFailedAttemptsCount: removedTooManyFailedAttemptsCount,
            removedTooManyItemsCount: removedTooManyItemsCount,
            remainingCount: items.count
        )
    }

    private func logCleanup(_ result: CleanupResult) {
        logger.info(
            """
            cleaned scrobble backlog: old=\(result.removedTooOldCount, privacy: .public), \
            failed=\(result.removedTooManyFailedAttemptsCount, privacy: .public), \
            excess=\(result.removedTooManyItemsCount, privacy: .public), \
            remaining=\(result.remainingCount, privacy: .public)
            """
        )
    }

    private func fileURL() -> URL {
        sharedFileURL() ?? legacyFileURL()
    }

    private func matchesPlaybackHistoryImport(
        item: Item,
        track: Track,
        startTimestamp: Int,
        playedAtTimestamp: Int,
        exactTimestampToleranceSeconds: Int,
        endTimestampToleranceSeconds: Int
    ) -> Bool {
        let evaluation = RecoveryDuplicateMatcher.evaluate(
            storedTrack: item.track,
            storedStartTimestamp: item.startTimestamp,
            storedSource: recoveryDuplicateStoredSource(for: item.origin),
            candidateTrack: track,
            candidateStartTimestamp: startTimestamp,
            candidatePlayedAtTimestamp: playedAtTimestamp,
            exactStartToleranceSeconds: exactTimestampToleranceSeconds,
            playedAtToleranceSeconds: endTimestampToleranceSeconds,
            weakStartToleranceSeconds: 0
        )
        return evaluation.level == .strongDuplicate
    }

    private func recoveryDuplicateStoredSource(for origin: Origin?) -> RecoveryDuplicateStoredSource {
        switch origin {
        case .live:
            return .live
        case .playbackHistory:
            return .playbackHistory
        case .recentlyPlayed:
            return .recentlyPlayed
        case .manual:
            return .manual
        case .none:
            return .backlog
        }
    }

    private func sharedFileURL() -> URL? {
        AppGroup.sharedDataDirectoryURL()?
            .appendingPathComponent("scrobble_backlog.json")
    }

    private func legacyFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? {
            logger.warning("applicationSupportDirectory unavailable; falling back to temporaryDirectory")
            return FileManager.default.temporaryDirectory
        }()
        let bundleID = Bundle.main.bundleIdentifier ?? "FastScrobbler"
        return base.appendingPathComponent(bundleID, isDirectory: true).appendingPathComponent("scrobble_backlog.json")
    }

    private func decodeItems(from data: Data) throws -> [Item] {
        if let persisted = try? JSONDecoder().decode([PersistedItem].self, from: data) {
            return persisted.map(\.item)
        }
        return try JSONDecoder().decode([Item].self, from: data)
    }

    private func deleteLegacyFileIfRedundant() {
        guard let sharedURL = sharedFileURL() else { return }
        let legacyURL = legacyFileURL()
        guard sharedURL.path != legacyURL.path else { return }
        guard FileManager.default.fileExists(atPath: sharedURL.path) else { return }
        guard FileManager.default.fileExists(atPath: legacyURL.path) else { return }
        try? FileManager.default.removeItem(at: legacyURL)
    }
}
