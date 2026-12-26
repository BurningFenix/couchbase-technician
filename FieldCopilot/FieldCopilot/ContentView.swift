import SwiftUI
import Observation

enum AppTab: Hashable {
    case work, ask, assets, parts, settings
}

/// Cross-tab navigation: detail screens can jump to Ask with an asset
/// context attached, and Siri can open a job, unit or part.
@Observable
@MainActor
final class AppRouter {
    static let shared = AppRouter()

    var selectedTab: AppTab = .work
    var workPath: [String] = []
    var assetsPath = NavigationPath()
    /// The part Siri asked to show; the Parts screen scrolls to it.
    var partToShow: String?
    /// The job screen being looked at, so Siri knows what "this job" is.
    var viewedJobId: String?

    func open(job id: String) {
        selectedTab = .work
        workPath = [id]
    }

    func open(asset id: String) {
        selectedTab = .assets
        assetsPath = NavigationPath([id])
    }

    func open(part id: String) {
        selectedTab = .parts
        partToShow = id
    }
}

struct ContentView: View {
    @Environment(DatabaseManager.self) private var dbManager
    @Environment(AppRouter.self) private var router
    @Environment(ChatEngine.self) private var chatEngine

    var body: some View {
        @Bindable var router = router
        Group {
            if dbManager.isReady {
                TabView(selection: $router.selectedTab) {
                    Tab("Work", systemImage: "list.clipboard", value: AppTab.work) {
                        WorkView()
                    }

                    Tab("Ask", systemImage: "questionmark.bubble", value: AppTab.ask) {
                        ChatAskView()
                    }

                    Tab("Assets", systemImage: "wrench.and.screwdriver", value: AppTab.assets) {
                        AssetsView()
                    }

                    Tab("Parts", systemImage: "shippingbox", value: AppTab.parts) {
                        PartsView()
                    }

                    Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                        SettingsView()
                    }
                }
            } else {
                VStack(spacing: 20) {
                    Image(systemName: "wrench.and.screwdriver.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.tint)
                    Text("FieldCopilot")
                        .font(.title2.bold())
                    ProgressView(value: dbManager.launchProgress)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 280)
                    Text(dbManager.statusMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                        .animation(.default, value: dbManager.statusMessage)
                }
                .padding()
            }
        }
        .task {
            await dbManager.initialize()
            chatEngine.prewarmQwenIfNeeded()
            guard dbManager.isReady else { return }
            JobClock.shared.resume()
            chatEngine.sendPendingQuestion()
            FieldIndex.refresh()
        }
        // Keeps the Lock Screen and Siri's index in step with every change:
        // the checklist, Siri, sync, a reset, or the other tech signing in.
        .onChange(of: dbManager.workOrdersRevision) {
            JobActivity.update()
            FieldIndex.refresh()
        }
    }
}
