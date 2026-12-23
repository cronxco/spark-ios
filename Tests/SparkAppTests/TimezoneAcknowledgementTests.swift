import Foundation
import Testing

@testable import Spark
@testable import SparkKit

@Suite("Timezone acknowledgement ordering", .serialized)
@MainActor
struct TimezoneAcknowledgementTests {
    private static let host = "timezone.spark.test"

    private let environment = APIEnvironment(
        baseURL: URL(string: "https://timezone.spark.test/api/v1/mobile")!,
        oauthAuthorizeURL: URL(string: "https://timezone.spark.test/oauth/authorize")!,
        name: "test"
    )

    /// Holds a response back until the test lets it go.
    private actor Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var isOpen = false

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            isOpen = true
            continuation?.resume()
            continuation = nil
        }
    }

    private func makeModel() throws -> AppModel {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AppStubURLProtocol.self]
        let model = AppModel(
            container: try SparkDataStore.makeInMemoryContainer(),
            environment: environment,
            session: URLSession(configuration: configuration),
            tokenStore: KeychainTokenStore(
                service: "co.cronx.sparkapp.tests.timezone.\(UUID().uuidString)",
                account: "test",
                accessGroup: nil
            ),
            purgeSpotlight: {}
        )
        model.session = .loggedIn
        return model
    }

    private func body(_ timezone: String) -> Data {
        Data(#"{"timezone":"\#(timezone)","source":"test"}"#.utf8)
    }

    @Test("a check that finishes after an acknowledgement does not restore the old timezone")
    func lateGetDoesNotOverwriteAcknowledgement() async throws {
        UserDefaults.sparkAppGroup.removeObject(forKey: "spark.timezone.rejectedPair")
        let device = TimeZone.autoupdatingCurrent.identifier
        let old = device == "Pacific/Auckland" ? "Europe/London" : "Pacific/Auckland"
        let gate = Gate()
        let model = try makeModel()

        await AppStubURLProtocol.set(host: Self.host) { [body] request in
            if request.httpMethod == "GET" {
                await gate.wait()
                return (body(old), 200, [:])
            }
            return (body(device), 200, [:])
        }

        let check = Task { await model.checkForTimezoneChange() }
        // Let the GET reach the gate before accepting.
        try await Task.sleep(for: .milliseconds(200))

        await model.acceptTimezoneChange(
            TimezoneChangePrompt(acknowledgedTimezone: old, deviceTimezone: device)
        )
        #expect(model.timezoneState?.timezone == device)

        await gate.open()
        await check.value

        #expect(model.timezoneState?.timezone == device)
        #expect(model.timezonePrompt == nil)
    }

    @Test("a check that finishes after sign-out writes nothing")
    func lateGetAfterSignOutIsDiscarded() async throws {
        UserDefaults.sparkAppGroup.removeObject(forKey: "spark.timezone.rejectedPair")
        let device = TimeZone.autoupdatingCurrent.identifier
        let old = device == "Pacific/Auckland" ? "Europe/London" : "Pacific/Auckland"
        let gate = Gate()
        let model = try makeModel()

        await AppStubURLProtocol.set(host: Self.host) { [body] request in
            if request.httpMethod == "GET" {
                await gate.wait()
                return (body(old), 200, [:])
            }
            return (Data(), 204, [:])
        }

        let check = Task { await model.checkForTimezoneChange() }
        try await Task.sleep(for: .milliseconds(200))

        await model.signOut()

        await gate.open()
        await check.value

        #expect(model.timezoneState == nil)
        #expect(model.timezonePrompt == nil)
    }
}
