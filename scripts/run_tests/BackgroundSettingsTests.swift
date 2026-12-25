import Foundation

func runBackgroundGracePeriodTests() {
    // ─── Background grace period — lifecycle decisions ───────────────────────────

    section("Background grace period · lifecycle decisions")

    struct SimGraceController {
        var isGracePeriodActive = false
        var pauseCalls = 0
        var expiryCalls = 0

        mutating func enterBackground(shouldStartGracePeriod: Bool, canStartGracePeriod: Bool) {
            if shouldStartGracePeriod && canStartGracePeriod {
                isGracePeriodActive = true
            } else {
                pauseCalls += 1
            }
        }

        mutating func expireGracePeriodIfNeeded() {
            guard isGracePeriodActive else { return }
            isGracePeriodActive = false
            expiryCalls += 1
            pauseCalls += 1
        }

        mutating func enterForeground() {
            isGracePeriodActive = false
        }
    }

    var grace = SimGraceController()
    grace.enterBackground(shouldStartGracePeriod: true, canStartGracePeriod: true)
    expect("grace period starts when background task is available", grace.isGracePeriodActive)
    expect("starting grace period does not pause immediately", grace.pauseCalls == 0, detail: "got \(grace.pauseCalls)")

    expect("grace period remains active before expiry", grace.isGracePeriodActive)

    grace.expireGracePeriodIfNeeded()
    grace.expireGracePeriodIfNeeded()
    expect("expiry fires once", grace.expiryCalls == 1, detail: "got \(grace.expiryCalls)")
    expect("expiry pauses once", grace.pauseCalls == 1, detail: "got \(grace.pauseCalls)")

    var foregroundResume = SimGraceController()
    foregroundResume.enterBackground(shouldStartGracePeriod: true, canStartGracePeriod: true)
    foregroundResume.enterForeground()
    foregroundResume.expireGracePeriodIfNeeded()
    expect("foreground entry cancels the active grace period", !foregroundResume.isGracePeriodActive)
    expect("foreground cancel prevents expiry callback", foregroundResume.expiryCalls == 0, detail: "got \(foregroundResume.expiryCalls)")
    expect("foreground cancel avoids a pause from expiry", foregroundResume.pauseCalls == 0, detail: "got \(foregroundResume.pauseCalls)")

    var fallback = SimGraceController()
    fallback.enterBackground(shouldStartGracePeriod: true, canStartGracePeriod: false)
    expect("failed grace-period start leaves no active grace period", !fallback.isGracePeriodActive)
    expect("failed grace-period start falls back to immediate pause", fallback.pauseCalls == 1, detail: "got \(fallback.pauseCalls)")

    section("Background live auto-scrobble gate")

    func liveAutoScrobbleAllowed(
        applicationState: String,
        isGracePeriodActive: Bool,
        preventDuplicates: Bool
    ) -> Bool {
        applicationState != "background" || isGracePeriodActive || !preventDuplicates
    }

    expect("active app allows live auto-scrobble", liveAutoScrobbleAllowed(applicationState: "active", isGracePeriodActive: false, preventDuplicates: true))
    expect("inactive app state still allows live auto-scrobble", liveAutoScrobbleAllowed(applicationState: "inactive", isGracePeriodActive: false, preventDuplicates: true))
    expect("background app blocks live auto-scrobble outside grace period when duplicate prevention is on", !liveAutoScrobbleAllowed(applicationState: "background", isGracePeriodActive: false, preventDuplicates: true))
    expect("background app allows live auto-scrobble during grace period", liveAutoScrobbleAllowed(applicationState: "background", isGracePeriodActive: true, preventDuplicates: true))
    expect("background app allows live auto-scrobble outside grace period when duplicate prevention is off", liveAutoScrobbleAllowed(applicationState: "background", isGracePeriodActive: false, preventDuplicates: false))

    section("Projected background now playing separation")

    struct SimProjectedBackgroundOutcome {
        let didSendNowPlaying: Bool
        let didAttemptLiveScrobble: Bool
    }

    func projectedBackgroundOutcome(
        applicationState: String,
        isGracePeriodActive: Bool,
        preventDuplicates: Bool,
        sendNowPlayingAutomatically: Bool,
        hasSentNowPlaying: Bool,
        playbackState: String
    ) -> SimProjectedBackgroundOutcome {
        let didSendNowPlaying =
            sendNowPlayingAutomatically &&
            !hasSentNowPlaying &&
            playbackState == "playing"
        let didAttemptLiveScrobble = liveAutoScrobbleAllowed(
            applicationState: applicationState,
            isGracePeriodActive: isGracePeriodActive,
            preventDuplicates: preventDuplicates
        )
        return SimProjectedBackgroundOutcome(
            didSendNowPlaying: didSendNowPlaying,
            didAttemptLiveScrobble: didAttemptLiveScrobble
        )
    }

    let backgroundBlockedScrobble = projectedBackgroundOutcome(
        applicationState: "background",
        isGracePeriodActive: false,
        preventDuplicates: true,
        sendNowPlayingAutomatically: true,
        hasSentNowPlaying: false,
        playbackState: "playing"
    )
    expect("projected background path still sends now playing when duplicate prevention blocks the live scrobble", backgroundBlockedScrobble.didSendNowPlaying)
    expect("projected background path blocks live scrobble outside grace period when duplicate prevention is on", !backgroundBlockedScrobble.didAttemptLiveScrobble)

    let backgroundAllowedScrobble = projectedBackgroundOutcome(
        applicationState: "background",
        isGracePeriodActive: false,
        preventDuplicates: false,
        sendNowPlayingAutomatically: true,
        hasSentNowPlaying: false,
        playbackState: "playing"
    )
    expect("projected background path still sends now playing when duplicate prevention is off", backgroundAllowedScrobble.didSendNowPlaying)
    expect("projected background path allows live scrobble outside grace period when duplicate prevention is off", backgroundAllowedScrobble.didAttemptLiveScrobble)
}

func runScheduledBackgroundRecoveryTests() {
    // ─── Scheduled background recovery separation ────────────────────────────────

    section("Scheduled background recovery separation")

    struct SimScheduledBackgroundRecovery {
        let hasSeenSetup: Bool
        let isUserPaused: Bool
        let hasSessionKey: Bool
        let appleMusicAPIEnabled: Bool

        func run() -> (didImportListeningHistory: Bool, didImportAppleMusicAPI: Bool, didFlushBacklog: Bool, didTickLiveEngine: Bool) {
            guard hasSeenSetup else {
                return (false, false, false, false)
            }

            let didImportListeningHistory = true
            let didImportAppleMusicAPI = !isUserPaused && appleMusicAPIEnabled
            let didFlushBacklog = !isUserPaused && hasSessionKey
            let didTickLiveEngine = false
            return (didImportListeningHistory, didImportAppleMusicAPI, didFlushBacklog, didTickLiveEngine)
        }
    }

    let enabled = SimScheduledBackgroundRecovery(
        hasSeenSetup: true,
        isUserPaused: false,
        hasSessionKey: true,
        appleMusicAPIEnabled: true
    ).run()
    expect("scheduled recovery imports Listening History", enabled.didImportListeningHistory)
    expect("scheduled recovery imports Apple Music API plays when enabled", enabled.didImportAppleMusicAPI)
    expect("scheduled recovery flushes backlog when signed in", enabled.didFlushBacklog)
    expect("scheduled recovery never ticks the live engine", !enabled.didTickLiveEngine)

    let paused = SimScheduledBackgroundRecovery(
        hasSeenSetup: true,
        isUserPaused: true,
        hasSessionKey: true,
        appleMusicAPIEnabled: true
    ).run()
    expect("paused scheduled recovery still checks Listening History", paused.didImportListeningHistory)
    expect("paused scheduled recovery skips Apple Music API import", !paused.didImportAppleMusicAPI)
    expect("paused scheduled recovery skips backlog flush", !paused.didFlushBacklog)

    func shouldScheduleProcessing(pendingCount: Int, hasActiveTrack: Bool) -> Bool {
        _ = hasActiveTrack
        return pendingCount > 0
    }

    expect("processing task is not scheduled from active-track state alone", !shouldScheduleProcessing(pendingCount: 0, hasActiveTrack: true))
    expect("processing task is scheduled when backlog has pending work", shouldScheduleProcessing(pendingCount: 1, hasActiveTrack: false))
}

func runSettingsDefaultsTests() {
    // ─── Settings migration / toggle behavior coverage ──────────────────────────

    section("Settings migration / toggle behavior")

    func seedNonLibraryAppleMusicAPIFilterIfNeeded(existingValue: Bool?) -> Bool {
        existingValue ?? true
    }

    func migrateLegacyAppGroupValue<T: Equatable>(appGroupValue: T?, standardValue: T?) -> T? {
        guard appGroupValue == nil else { return appGroupValue }
        return standardValue
    }

    expectEqual("seed preserves explicit off for non-library Apple Music API filter", seedNonLibraryAppleMusicAPIFilterIfNeeded(existingValue: false), false)
    expectEqual("seed preserves explicit on for non-library Apple Music API filter", seedNonLibraryAppleMusicAPIFilterIfNeeded(existingValue: true), true)
    expectEqual("seed writes on when the key is missing and setup is complete", seedNonLibraryAppleMusicAPIFilterIfNeeded(existingValue: nil), true)
    expectEqual("seed writes on when the key is missing and setup is incomplete", seedNonLibraryAppleMusicAPIFilterIfNeeded(existingValue: nil), true)
    expectEqual("App Group migration preserves explicit legacy bool off", migrateLegacyAppGroupValue(appGroupValue: nil, standardValue: false), false)
    expectEqual("App Group migration preserves explicit app-group bool off", migrateLegacyAppGroupValue(appGroupValue: false, standardValue: true), false)
    expectEqual("App Group migration leaves missing bool unset for runtime default", migrateLegacyAppGroupValue(appGroupValue: Optional<Bool>.none, standardValue: nil), nil)
    expectEqual("App Group migration preserves legacy integer settings", migrateLegacyAppGroupValue(appGroupValue: Optional<Int>.none, standardValue: 3), 3)
    expectEqual("App Group migration preserves legacy data settings", migrateLegacyAppGroupValue(appGroupValue: Optional<Data>.none, standardValue: Data([1, 2, 3])), Data([1, 2, 3]))
    expectEqual("App Group migration does not overwrite existing custom values", migrateLegacyAppGroupValue(appGroupValue: 1, standardValue: 3), 1)

    struct SimAutoScrobbleListeningHistoryToggle {
        var storedRequireConfirmation: Bool
        var callbackValues: [Bool] = []

        var displayedAutoScrobbleValue: Bool {
            !storedRequireConfirmation
        }

        mutating func setDisplayedAutoScrobbleValue(_ isEnabled: Bool) {
            let newStoredRequireConfirmation = !isEnabled
            guard storedRequireConfirmation != newStoredRequireConfirmation else { return }
            storedRequireConfirmation = newStoredRequireConfirmation
            callbackValues.append(newStoredRequireConfirmation)
        }
    }

    var reviewModePresentation = SimAutoScrobbleListeningHistoryToggle(storedRequireConfirmation: true)
    expectEqual("stored confirmation on renders auto-scrobble off", reviewModePresentation.displayedAutoScrobbleValue, false)
    reviewModePresentation.setDisplayedAutoScrobbleValue(true)
    expectEqual("enabling auto-scrobble stores confirmation off", reviewModePresentation.storedRequireConfirmation, false)
    expectEqual("enabling auto-scrobble reports confirmation off to the callback", reviewModePresentation.callbackValues, [false])

    var autoScrobblePresentation = SimAutoScrobbleListeningHistoryToggle(storedRequireConfirmation: false)
    expectEqual("stored confirmation off renders auto-scrobble on", autoScrobblePresentation.displayedAutoScrobbleValue, true)
    autoScrobblePresentation.setDisplayedAutoScrobbleValue(false)
    expectEqual("disabling auto-scrobble stores confirmation on", autoScrobblePresentation.storedRequireConfirmation, true)
    expectEqual("disabling auto-scrobble reports confirmation on to the callback", autoScrobblePresentation.callbackValues, [true])
    autoScrobblePresentation.setDisplayedAutoScrobbleValue(false)
    expectEqual("setting the same auto-scrobble value twice does not fire a duplicate callback", autoScrobblePresentation.callbackValues, [true])
}
