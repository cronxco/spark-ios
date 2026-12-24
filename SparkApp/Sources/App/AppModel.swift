import Foundation
import Observation
import Sentry
import SparkHealth
import SparkIntelligence
import SparkKit
import SparkSync
import SwiftData
import UserNotifications
import WidgetKit

enum SessionState: Equatable {
    case unknown
    case loggedOut
    case loggedIn
}

enum AppRoute: Hashable {
    case today(date: Date?)
    case day(Date)
    case event(id: String)
    case object(id: String)
    case block(id: String)
    case metric(identifier: String)
    case place(id: String)
    case anomaly(id: String)
    case integration(service: String)
    case integrationReauth(id: String)
    case knowledgeTask(id: String)
    case knowledgeProject(id: String)
    case account(id: String)
    case tag(name: String, type: String?)
}

/// A device timezone that differs from the one Spark uses, waiting for the
/// user to say whether Spark should follow it (CRX-724).
struct TimezoneChangePrompt: Identifiable, Equatable {
    let acknowledgedTimezone: String
    let deviceTimezone: String
    var id: String {
        TimezoneChangePolicy.rejectionKey(
            acknowledgedTimezone: acknowledgedTimezone,
            deviceTimezone: deviceTimezone
        )
    }
}

struct TimezoneUpdateError: Identifiable, Equatable {
    let prompt: TimezoneChangePrompt
    let message: String
    let id = UUID()
}

@MainActor
@Observable
final class AppModel {
    static let shared: AppModel = {
        // `AppModel.shared` throws in a non-runtime context would be worse than
        // falling back to an in-memory container — the container only matters
        // on a real device where the App Group is reachable. Simulator test
        // runs without entitlements should still render.
        let container: ModelContainer
        do {
            container = try SparkDataStore.makeContainer()
        } catch {
            SparkObservability.captureHandled(error)
            container = (try? SparkDataStore.makeInMemoryContainer()) ?? {
                fatalError("Unable to bootstrap any SwiftData container: \(error)")
            }()
        }
        return AppModel(container: container)
    }()

    let container: ModelContainer
    let tokenStore: KeychainTokenStore
    let etagCache: ETagCache
    let apiClient: APIClient
    let authService: AuthenticationService
    let healthPermissions = HealthKitPermissionManager.shared
    let reverb: ReverbClient

    var session: SessionState = .unknown
    var onboardingComplete: Bool
    var lastError: String?
    var pendingRoute: AppRoute?
    /// Screen a line typed into Chat asked to open; MainTabView and
    /// ExploreView consume it.
    var pendingDestination: CmdDestination?
    /// Query handed over by the Search Spark intent, applied by SearchView.
    var pendingSearchQuery: String?
    var timezonePrompt: TimezoneChangePrompt?
    var timezoneUpdateError: TimezoneUpdateError?
    /// The timezone Spark uses: the latest acknowledgement, or the profile
    /// fallback when there is none.
    private(set) var timezoneState: CheckInTimezone?
    /// Bumped after an acknowledgement so timezone-sensitive screens reload.
    private(set) var timezoneRefreshRevision = 0
    private(set) var lastSyncAt: Date = .distantPast
    private(set) var profile: UserProfile? {
        didSet {
            if let name = profile?.name {
                UserDefaults.sparkAppGroup.set(name, forKey: "spark.profile.name")
            }
        }
    }
    private var deviceRegistrationTask: Task<Void, Never>?
    private var entityRefreshTask: Task<Void, Never>?
    private var foregroundIndexTask: Task<Void, Never>?
    private var isSigningOut = false
    private var deviceRegistrationTokenInFlight: String?
    /// Bumped whenever a timezone result stops being trustworthy: an
    /// acknowledgement starts or finishes, or the session ends. A request
    /// applies its result only if the epoch is unchanged since it started.
    private var timezoneEpoch = 0
    /// The epoch of the check in flight, so a new session can start its own.
    private var timezoneCheckEpoch: Int?
    private var timezoneObserver: NSObjectProtocol?
    private static let rejectedTimezonePairKey = "spark.timezone.rejectedPair"
    private let purgeDataStore: @MainActor (ModelContainer) throws -> Void
    private let purgeSpotlight: @MainActor () async throws -> Void

    /// Re-indexes Spotlight at most once an hour while the app is in use, so
    /// Siri sees today's data without waiting for the nightly background task.
    func indexSpotlightIfDue() async {
        guard !isSigningOut else { return }
        let key = "spark.spotlight.lastForegroundIndexAt"
        let defaults = UserDefaults.sparkAppGroup
        if let last = defaults.object(forKey: key) as? Date, Date.now.timeIntervalSince(last) < 3600 {
            return
        }
        guard foregroundIndexTask == nil else { return }

        let task = Task { @MainActor in
            guard await tokenStore.accessToken() != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, session == .loggedIn else { return }

            let client = apiClient
            let store = container
            let refresh = Task { @MainActor in
                await EntityCacheRefresher.refresh(using: client, container: store)
            }
            entityRefreshTask = refresh
            await refresh.value
            entityRefreshTask = nil
            guard !Task.isCancelled else { return }

            await SpotlightIndexer.indexBatch(container: container)
            defaults.set(Date.now, forKey: key)
        }
        foregroundIndexTask = task
        await task.value
        foregroundIndexTask = nil
    }

    init(
        container: ModelContainer,
        environment: APIEnvironment = .current(),
        session: URLSession = .shared,
        tokenStore: KeychainTokenStore = KeychainTokenStore(),
        etagCache: ETagCache = ETagCache(),
        purgeDataStore: @escaping @MainActor (ModelContainer) throws -> Void = { container in
            try SparkDataStore.purgeAll(in: container)
        },
        purgeSpotlight: @escaping @MainActor () async throws -> Void = {
            try await SpotlightIndexer.purgeAll()
        }
    ) {
        self.container = container
        let client = APIClient(
            environment: environment,
            session: session,
            tokenStore: tokenStore,
            etagCache: etagCache
        )
        self.tokenStore = tokenStore
        self.etagCache = etagCache
        self.apiClient = client
        self.authService = AuthenticationService(
            environment: environment,
            tokenStore: tokenStore,
            apiClient: client
        )
        self.reverb = ReverbClient(tokenStore: tokenStore)
        self.purgeDataStore = purgeDataStore
        self.purgeSpotlight = purgeSpotlight
        self.onboardingComplete = UserDefaults(suiteName: "group.co.cronx.sparkapp")?.bool(forKey: "onboarding.completed") == true
        if let cachedName = UserDefaults.sparkAppGroup.string(forKey: "spark.profile.name"), !cachedName.isEmpty {
            self.profile = UserProfile(id: "", name: cachedName, email: "")
        }
        timezoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.checkForTimezoneChange()
            }
        }
    }

    func bootstrap() async {
        clearLegacyCheckInKeysIfNeeded()
        if let token = await tokenStore.accessToken() {
            onboardingComplete = true
            session = .loggedIn
            if UserDefaults.sparkAppGroup.string(forKey: Self.pendingDeviceRevocationKey) != nil {
                await signOut()
                return
            }
            await registerDevice()
            await fetchAndCacheUserId()
            configureHealthUploader(accessToken: token)
            consumePendingIntentRoute()
            await wireReverbHandler()
            await reverbConnect()
            await checkForTimezoneChange()
        } else {
            session = .loggedOut
        }
    }

    private static let legacyCheckInMigrationKey = "spark.checkin.legacyCleared.v1"

    private func clearLegacyCheckInKeysIfNeeded() {
        let defaults = UserDefaults.sparkAppGroup
        guard !defaults.bool(forKey: Self.legacyCheckInMigrationKey) else { return }
        let legacyKeys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("checkin_") }
        for key in legacyKeys { defaults.removeObject(forKey: key) }
        defaults.set(true, forKey: Self.legacyCheckInMigrationKey)
    }

    private func wireReverbHandler() async {
        let client = apiClient
        let cont = container
        await reverb.addHandler { event in
            if ["notification.received", "action_progress.updated"].contains(event.eventName) {
                Task { @MainActor in
                    NotificationCenter.default.post(name: .sparkNotificationFeedChanged, object: nil)
                }
            }
            let syncEvents: Set<String> = [
                "event.created", "event.updated", "event.deleted",
                "anomaly.raised", "notification.received",
            ]
            guard syncEvents.contains(event.eventName) else { return }
            Task { @MainActor in
                let didSync = await DeltaSyncer.sync(using: client, container: cont)
                if didSync { self.lastSyncAt = .now }
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }

    /// Connect Reverb when the app is in the foreground.
    /// The user ID is cached in UserDefaults after bootstrap via GET /me.
    func reverbConnect() async {
        guard session == .loggedIn else { return }
        if UserDefaults.sparkAppGroup.string(forKey: Self.pendingDeviceRevocationKey) != nil {
            await signOut()
            return
        }
        let userId = UserDefaults.sparkAppGroup.string(forKey: "spark.userId") ?? ""
        guard !userId.isEmpty else { return }
        await reverb.connect(userId: userId)
    }

    /// Disconnect Reverb when the app moves to the background.
    func reverbDisconnect() async {
        await reverb.disconnect()
    }

    /// Parse a `kind:id` route string into an `AppRoute`.
    ///
    /// Shared by the AppIntent hand-off and by notification taps so there is
    /// one vocabulary rather than two parsers that drift. Returns nil for
    /// kinds that are not navigation (`action`, `search`).
    static func route(from raw: String) -> AppRoute? {
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        guard let kind = parts.first else { return nil }

        switch kind {
        case "today": return .today(date: nil)
        case "event": return parts.count > 1 ? .event(id: parts[1]) : nil
        case "object": return parts.count > 1 ? .object(id: parts[1]) : nil
        case "block": return parts.count > 1 ? .block(id: parts[1]) : nil
        case "metric": return parts.count > 1 ? .metric(identifier: parts[1]) : nil
        case "place": return parts.count > 1 ? .place(id: parts[1]) : nil
        case "anomaly": return parts.count > 1 ? .anomaly(id: parts[1]) : nil
        case "integration": return parts.count > 1 ? .integration(service: parts[1]) : nil
        case "integration-reauth": return parts.count > 1 ? .integrationReauth(id: parts[1]) : nil
        case "task": return parts.count > 1 ? .knowledgeTask(id: parts[1]) : nil
        case "project": return parts.count > 1 ? .knowledgeProject(id: parts[1]) : nil
        case "account": return parts.count > 1 ? .account(id: parts[1]) : nil
        default: return nil
        }
    }

    /// Read a route written by an AppIntent (from the extension process) and
    /// navigate to it. Consumed once to prevent stale navigation on re-launch.
    ///
    /// Runs at bootstrap and whenever the app becomes active, so an intent that
    /// opens an already-running app is handled then rather than on the next
    /// cold launch.
    func consumePendingIntentRoute() {
        guard session == .loggedIn else { return }
        let defaults = UserDefaults(suiteName: "group.co.cronx.sparkapp")
        guard let raw = defaults?.string(forKey: "spark.pendingRoute") else { return }
        defaults?.removeObject(forKey: "spark.pendingRoute")
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        guard let kind = parts.first else { return }

        if let route = Self.route(from: raw) {
            pendingRoute = route
            return
        }

        switch kind {
        case "search":
            if parts.count > 1, !parts[1].isEmpty { pendingSearchQuery = parts[1] }
        case "action":
            if parts.last == "startSleep" {
                Task { await LiveActivityManager.shared.startSleepActivity(bedtime: .now, targetWakeTime: nil) }
            } else if parts.last == "endSleep" {
                Task { await LiveActivityManager.shared.endSleepActivity(score: 0, durationMinutes: 0) }
            }
        default: break
        }
    }

    private func fetchAndCacheUserId() async {
        guard let fetched = try? await apiClient.request(MeEndpoint.get()) else { return }
        #if DEBUG
        if let previous = UserDefaults.sparkAppGroup.string(forKey: "spark.userId"), previous != fetched.id {
            APISessionStore.shared.clear()
        }
        #endif
        profile = fetched
        UserDefaults.sparkAppGroup.set(fetched.id, forKey: "spark.userId")
    }

    private func configureHealthUploader(accessToken: String) {
        HealthSampleUploader.shared.configure(
            environment: APIEnvironment.current(),
            accessToken: accessToken
        )
    }

    func registerDevice() async {
        guard session == .loggedIn, await tokenStore.accessToken() != nil else { return }

        while true {
            guard let apnsToken = UserDefaults.sparkAppGroup.string(forKey: "spark.apnsToken") else { return }

            if let deviceRegistrationTask {
                let tokenInFlight = deviceRegistrationTokenInFlight
                await deviceRegistrationTask.value
                if tokenInFlight == apnsToken {
                    return
                }
                continue
            }

            let task = Task { @MainActor [apiClient] in
            #if canImport(UIKit)
                let name = UIDevice.current.name
                let osVersion = UIDevice.current.systemVersion
            #else
                let name = "Unknown"
                let osVersion = "Unknown"
            #endif

                let info = Bundle.main.infoDictionary
                let appVersion = info?["CFBundleShortVersionString"] as? String ?? "0.0.0"
                let bundleId = Bundle.main.bundleIdentifier ?? "co.cronx.sparkapp"
            #if DEBUG
                let appEnvironment = "sandbox"
            #else
                let appEnvironment = "production"
            #endif

                // Retried on the next launch or foreground. Reported rather
                // than swallowed, so a device that never registers is visible.
                do {
                    let registered = try await apiClient.request(DevicesEndpoint.register(
                        name: name, platform: "ios",
                        apnsToken: apnsToken, appEnvironment: appEnvironment,
                        appVersion: appVersion, bundleId: bundleId, osVersion: osVersion
                    ))
                    UserDefaults.sparkAppGroup.set(registered.id, forKey: "spark.apnsDeviceId")
                } catch {
                    SparkObservability.captureHandled(error)
                }
            }
            deviceRegistrationTokenInFlight = apnsToken
            deviceRegistrationTask = task
            await task.value
            deviceRegistrationTask = nil
            deviceRegistrationTokenInFlight = nil
            return
        }
    }

    func sendTestPush() async throws {
        _ = try await apiClient.request(DevicesEndpoint.sendTestPush())
    }

    // MARK: - Timezone acknowledgement (CRX-724)

    /// Compares the device's IANA timezone with the one Spark uses and asks
    /// the user when they differ, unless they already declined this exact pair.
    /// `forcePrompt` ignores an earlier decline (Profile → Reconsider).
    func checkForTimezoneChange(forcePrompt: Bool = false) async {
        guard session == .loggedIn, !isSigningOut, timezoneCheckEpoch != timezoneEpoch else { return }
        let epoch = timezoneEpoch
        timezoneCheckEpoch = epoch
        defer {
            if timezoneCheckEpoch == epoch { timezoneCheckEpoch = nil }
        }

        do {
            let state = try await apiClient.request(CheckInsEndpoint.timezone())
            // An acknowledgement or sign-out happened while this was in flight.
            guard epoch == timezoneEpoch else { return }
            timezoneState = state
            let deviceTimezone = TimeZone.autoupdatingCurrent.identifier
            let rejectedKey = forcePrompt
                ? nil
                : UserDefaults.sparkAppGroup.string(forKey: Self.rejectedTimezonePairKey)

            if TimezoneChangePolicy.shouldPrompt(
                acknowledgedTimezone: state.timezone,
                deviceTimezone: deviceTimezone,
                rejectedKey: rejectedKey
            ) {
                timezonePrompt = TimezoneChangePrompt(
                    acknowledgedTimezone: state.timezone,
                    deviceTimezone: deviceTimezone
                )
            } else {
                timezonePrompt = nil
            }
        } catch is CancellationError {
        } catch APIError.transport(let underlying)
            where (underlying as? URLError)?.code == .cancelled {
        } catch {
            SparkObservability.captureHandled(error)
        }
    }

    func rejectTimezoneChange(_ prompt: TimezoneChangePrompt) {
        UserDefaults.sparkAppGroup.set(prompt.id, forKey: Self.rejectedTimezonePairKey)
        timezonePrompt = nil
    }

    /// Records the device timezone as Spark's timezone, then refreshes the
    /// screens and widgets that depend on it. Keeps the server's answer rather
    /// than assuming the POST did what was asked.
    func acceptTimezoneChange(_ prompt: TimezoneChangePrompt) async {
        timezonePrompt = nil
        timezoneUpdateError = nil
        // Checks that started before this are now stale.
        timezoneEpoch += 1
        let epoch = timezoneEpoch

        do {
            let state = try await apiClient.request(
                CheckInsEndpoint.setTimezone(
                    prompt.deviceTimezone,
                    previous: prompt.acknowledgedTimezone,
                    deviceID: UserDefaults.sparkAppGroup.string(forKey: "spark.apnsDeviceId")
                )
            )
            // The session ended while the request was in flight.
            guard epoch == timezoneEpoch else { return }
            timezoneState = state
            // Checks begun while the POST was in flight carry the old state,
            // so drop their prompt and re-evaluate against the device now:
            // the device may have changed again while the POST was pending.
            timezoneEpoch += 1
            let deviceTimezone = TimeZone.autoupdatingCurrent.identifier
            timezonePrompt = TimezoneChangePolicy.shouldPrompt(
                acknowledgedTimezone: state.timezone,
                deviceTimezone: deviceTimezone,
                rejectedKey: nil
            ) ? TimezoneChangePrompt(
                acknowledgedTimezone: state.timezone,
                deviceTimezone: deviceTimezone
            ) : nil
            UserDefaults.sparkAppGroup.removeObject(forKey: Self.rejectedTimezonePairKey)
            await etagCache.clearAll()
            timezoneRefreshRevision += 1
            WidgetCenter.shared.reloadAllTimelines()
        } catch {
            SparkObservability.captureHandled(error)
            guard epoch == timezoneEpoch else { return }
            timezoneEpoch += 1
            timezoneUpdateError = TimezoneUpdateError(
                prompt: prompt,
                message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            )
        }
    }

    func reconsiderTimezoneChange() async {
        UserDefaults.sparkAppGroup.removeObject(forKey: Self.rejectedTimezonePairKey)
        await checkForTimezoneChange(forcePrompt: true)
    }

    func signIn(anchor: ASPresentationAnchorHandle) async {
        do {
            try await authService.signIn(presentationAnchor: anchor.value)
            session = .loggedIn
            await fetchAndCacheUserId()
            await registerDevice()
            await checkForTimezoneChange()
            lastError = nil
        } catch AuthenticationError.cancelled {
            lastError = nil
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            if case let APIError.httpStatus(status, _, url) = error {
                SentrySDK.capture(message: "Auth sign-in HTTP error \(status) at \(url.absoluteString)")
            }
            SentrySDK.capture(error: error)
        }
    }

    /// App Group defaults that belong to the signed-in user.
    ///
    /// `spark.env.name` is deliberately absent: it is a build/environment
    /// override, not user data, and clearing it would silently move the next
    /// sign-in back to production.
    private static let userScopedDefaultsKeys = [
        "spark.userId",
        "spark.profile.name",
        "spark.apnsToken",
        "spark.apnsDeviceId",
        "onboarding.completed",
        "onboarding.lastStep",
        "health.upload.enabled",
        "spark.background.mode",
        "spark.checkin.legacyCleared.v1",
    ]

    /// Set while a server-side revocation is owed.
    ///
    /// Holds only an opaque device id — never a credential — so it is safe to
    /// persist across launches until the revocation succeeds.
    static let pendingDeviceRevocationKey = "spark.pendingDeviceRevocation"

    /// Ends the session and removes every trace of the departing user.
    ///
    /// One idempotent coordinator rather than a sequence spread across views:
    /// sign-out previously revoked the device registration and cleared the
    /// token pair and ETags, but left SwiftData, the App Group defaults, the
    /// Core Spotlight index, delivered notifications and the APNs registration
    /// intact — all of which the next account could see. `spark.profile.name`
    /// was even re-read at init, so the previous user's display name came back.
    ///
    /// Revocation and privacy-sensitive local erasure must complete before the
    /// credentials are cleared and another account can enter the shared store.
    func signOut() async {
        isSigningOut = true
        defer { isSigningOut = false }

        guard await revokeRemoteDevice() else {
            lastError = "Couldn't revoke this device. Spark will retry when the connection returns."
            return
        }

        do {
            try await purgeLocalState()
            UserDefaults.sparkAppGroup.removeObject(forKey: Self.pendingDeviceRevocationKey)
            session = .loggedOut
            lastError = nil
        } catch {
            SparkObservability.captureHandled(error)
            SentrySDK.capture(error: error)
            lastError = "Couldn't finish signing out. Please try again before changing accounts."
        }
    }

    /// Revokes a pending device while this account's authorization is intact.
    private func revokeRemoteDevice() async -> Bool {
        let defaults = UserDefaults.sparkAppGroup
        let deviceId = defaults.string(forKey: Self.pendingDeviceRevocationKey)
            ?? defaults.string(forKey: "spark.apnsDeviceId")

        if let deviceId {
            // Persist before the request so termination or an offline failure
            // cannot lose the id needed by the foreground retry.
            defaults.set(deviceId, forKey: Self.pendingDeviceRevocationKey)

            guard await tokenStore.accessToken() != nil else { return false }
            do {
                _ = try await apiClient.request(DevicesEndpoint.revoke(id: deviceId))
            } catch APIError.httpStatus(404, _, _) {
                // A missing device is terminal: the desired server state has
                // already been reached.
            } catch {
                SparkObservability.captureHandled(error)
                return false
            }
        }

        return true
    }

    /// Removes all locally held user state. Idempotent.
    private func purgeLocalState() async throws {
        // A refresh still awaiting the API must not save the departing
        // account's entities back after the stores are erased.
        foregroundIndexTask?.cancel()
        entityRefreshTask?.cancel()
        await foregroundIndexTask?.value
        await entityRefreshTask?.value
        foregroundIndexTask = nil
        entityRefreshTask = nil

        // Both durable stores are erased before credentials. If either throws,
        // the current account stays active and can safely retry; a second
        // account is never admitted to partially purged shared state.
        try purgeDataStore(container)
        try KnowledgeTasksViewModel.clearAccounts()
        try await purgeSpotlight()

        // Invalidate the remote session only once durable local erasure has
        // succeeded. Until this point a failed purge must keep the departing
        // account usable so sign-out can be retried safely.
        if await tokenStore.accessToken() != nil {
            _ = try? await apiClient.request(SessionEndpoint.logout())
        }

        for key in Self.userScopedDefaultsKeys {
            UserDefaults.sparkAppGroup.removeObject(forKey: key)
        }

        // Recent searches live in standard defaults rather than the App Group.
        RecentSearchStore().clear()
        CmdQueue().clear()
        CmdRecentStore().clear()

        await authService.signOut()
        await etagCache.clearAll()
        #if DEBUG
        APISessionStore.shared.clear()
        #endif
        profile = nil
        pendingRoute = nil
        timezoneEpoch += 1
        timezoneState = nil
        timezonePrompt = nil
        timezoneUpdateError = nil
        UserDefaults.sparkAppGroup.removeObject(forKey: Self.rejectedTimezonePairKey)

        await endAllLiveActivities()
        await reverbDisconnect()

        clearDeliveredNotifications()
        unregisterForRemoteNotifications()

        WidgetCenter.shared.reloadAllTimelines()
    }

    private func endAllLiveActivities() async {
        await LiveActivityManager.shared.endAll()
    }

    /// Clears notifications already sitting in Notification Center.
    ///
    /// Delivered notifications survive sign-out and can carry the departing
    /// user's content in their title and body.
    private func clearDeliveredNotifications() {
        #if canImport(UIKit)
            let center = UNUserNotificationCenter.current()
            center.removeAllDeliveredNotifications()
            center.removeAllPendingNotificationRequests()
            center.setBadgeCount(0)
        #endif
    }

    /// Stops APNs delivery to this install.
    ///
    /// Without this the device keeps its APNs registration after sign-out, so
    /// pushes intended for the previous user can still arrive.
    private func unregisterForRemoteNotifications() {
        #if canImport(UIKit)
            UIApplication.shared.unregisterForRemoteNotifications()
        #endif
    }
}

extension Notification.Name {
    static let sparkNotificationFeedChanged = Notification.Name("spark.notificationFeedChanged")
}

#if canImport(UIKit)
import AuthenticationServices
import UIKit

/// Thin wrapper around `ASPresentationAnchor` so the model stays UIKit-agnostic
/// for testability while still giving `AuthenticationService` the window it
/// needs.
struct ASPresentationAnchorHandle {
    let value: ASPresentationAnchor

    @MainActor
    static func current() -> ASPresentationAnchorHandle? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard
            let anchor = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
                ?? scenes.first.map(UIWindow.init(windowScene:))
        else { return nil }
        return .init(value: anchor)
    }
}
#endif
