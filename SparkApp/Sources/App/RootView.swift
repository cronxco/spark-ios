import SparkKit
import SparkUI
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Group {
            switch model.session {
            case .unknown:
                ProgressView()
            case .loggedOut:
                OnboardingFlow(isComplete: $model.onboardingComplete)
            case .loggedIn:
                if model.onboardingComplete {
                    MainTabView()
                } else {
                    OnboardingFlow(isComplete: $model.onboardingComplete)
                }
            }
        }
        .task { await model.bootstrap() }
        .alert(
            "Timezone Change",
            isPresented: Binding(
                get: { model.timezonePrompt != nil },
                set: { if !$0 { model.timezonePrompt = nil } }
            ),
            presenting: model.timezonePrompt
        ) { prompt in
            Button("Use New Timezone") {
                Task { await model.acceptTimezoneChange(prompt) }
            }
            Button("Keep \(prompt.acknowledgedTimezone)", role: .cancel) {
                model.rejectTimezoneChange(prompt)
            }
        } message: { prompt in
            Text("Your device is now using \(prompt.deviceTimezone). Should Spark use this timezone?")
        }
        .alert(
            "Couldn't Update Timezone",
            isPresented: Binding(
                get: { model.timezoneUpdateError != nil },
                set: { if !$0 { model.timezoneUpdateError = nil } }
            ),
            presenting: model.timezoneUpdateError
        ) { failure in
            Button("Try Again") {
                Task { await model.acceptTimezoneChange(failure.prompt) }
            }
            Button("Cancel", role: .cancel) {
                model.timezoneUpdateError = nil
            }
        } message: { failure in
            Text("\(failure.message)\n\nWe couldn't confirm the change. Check Profile for the timezone Spark is using.")
        }
        .onOpenURL(perform: handle(url:))
        .environment(\.openURL, OpenURLAction { url in
            // In-app deep links embedded in rendered prose (e.g. Flint digest
            // markdown). Anything not a navigable Spark route falls through to
            // the system (real external links still open in Safari).
            guard let link = DeepLink.parse(url), link.detailRoute != nil || link.isKnowledgeLink else {
                return .systemAction
            }
            handle(url: url)
            return .handled
        })
    }

    private func handle(url: URL) {
        guard let link = DeepLink.parse(url) else { return }
        switch link {
        case .authCallback:
            break
        case .today(let date):
            model.pendingRoute = .today(date: date)
        case .day(let date):
            model.pendingRoute = .day(date)
        case .event(let id):
            model.pendingRoute = .event(id: id)
        case .object(let id):
            model.pendingRoute = .object(id: id)
        case .block(let id):
            model.pendingRoute = .block(id: id)
        case .task(let id): model.pendingRoute = .knowledgeTask(id: id)
        case .project(let id): model.pendingRoute = .knowledgeProject(id: id)
        case .metric(let identifier):
            model.pendingRoute = .metric(identifier: identifier)
        case .place(let id):
            model.pendingRoute = .place(id: id)
        case .anomaly(let id):
            model.pendingRoute = .anomaly(id: id)
        case .integration(let service):
            model.pendingRoute = .integration(service: service)
        case .tag(let name):
            model.pendingRoute = .tag(name: name, type: nil)
        }
    }
}
