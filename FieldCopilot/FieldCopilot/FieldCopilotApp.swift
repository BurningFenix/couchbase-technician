import SwiftUI

@main
struct FieldCopilotApp: App {
    @State private var dbManager = DatabaseManager.shared
    @State private var chatEngine = ChatEngine.shared
    @State private var router = AppRouter.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(dbManager)
                .environment(chatEngine)
                .environment(router)
                .task {
                    chatEngine.attach(dbManager)
                }
                // A tap on the clocked-in job's Live Activity.
                .onOpenURL { url in
                    guard url.scheme == "fieldcopilot", url.host() == "job",
                          let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value
                    else { return }
                    router.open(job: id)
                }
                // Hand MLX's cached GPU buffers back before iOS has to
                // terminate the app to reclaim memory.
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    QwenLLMService.releaseCachedMemory()
                }
        }
    }
}
