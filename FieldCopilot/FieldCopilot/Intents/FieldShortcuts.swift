import AppIntents

/// Ready-made shortcuts for Spotlight, the Action button and the Shortcuts
/// app, and the phrases Siri knows on iOS 27.0 to 27.2. Siri AI (27.3) uses
/// the tools in FieldIntents instead. Apple allows ten.
struct FieldShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NextJobIntent(), phrases: [
            "What’s my next job in \(.applicationName)",
            "Where am I going next in \(.applicationName)",
            "Next job in \(.applicationName)",
        ], shortTitle: "Next Job", systemImageName: "list.clipboard")

        AppShortcut(intent: JobBriefingIntent(), phrases: [
            "Brief me in \(.applicationName)",
            "Tell me about this job in \(.applicationName)",
            "What’s wrong with this unit in \(.applicationName)",
        ], shortTitle: "Job Briefing", systemImageName: "exclamationmark.bubble")

        AppShortcut(intent: NextStepIntent(), phrases: [
            "What’s the next step in \(.applicationName)",
            "What do I do next in \(.applicationName)",
        ], shortTitle: "Next Step", systemImageName: "checklist")

        AppShortcut(intent: CheckStepIntent(), phrases: [
            "Check off this step in \(.applicationName)",
            "Step done in \(.applicationName)",
        ], shortTitle: "Check Off Step", systemImageName: "checkmark.circle")

        AppShortcut(intent: RefrigerantCheckIntent(), phrases: [
            "Check my superheat in \(.applicationName)",
            "Check my subcooling in \(.applicationName)",
            "Check a pressure in \(.applicationName)",
        ], shortTitle: "Superheat Check", systemImageName: "gauge.with.dots.needle.33percent")

        AppShortcut(intent: PartStockIntent(), phrases: [
            "Do I have the part in \(.applicationName)",
            "Check a part in \(.applicationName)",
        ], shortTitle: "Part Stock", systemImageName: "shippingbox")

        AppShortcut(intent: RepairHistoryIntent(), phrases: [
            "What fixed this before in \(.applicationName)",
            "Has this happened before in \(.applicationName)",
        ], shortTitle: "Past Fixes", systemImageName: "clock.arrow.circlepath")

        AppShortcut(intent: ClockInIntent(), phrases: [
            "Clock me in with \(.applicationName)",
            "Clock in with \(.applicationName)",
        ], shortTitle: "Clock In", systemImageName: "stopwatch")

        AppShortcut(intent: ClockOutIntent(), phrases: [
            "Clock me out with \(.applicationName)",
            "Clock out with \(.applicationName)",
        ], shortTitle: "Clock Out", systemImageName: "stopwatch.fill")

        AppShortcut(intent: AskFieldAssistIntent(), phrases: [
            "Ask \(.applicationName)",
            "Ask \(.applicationName) a question",
        ], shortTitle: "Ask Field Assist", systemImageName: "questionmark.bubble")
    }
}
