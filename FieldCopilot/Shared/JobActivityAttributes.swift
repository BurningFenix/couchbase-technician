import ActivityKit
import Foundation

/// What the clocked-in job shows on the Lock Screen and in the Dynamic
/// Island. The app fills it from Couchbase Lite; the widget extension only
/// draws it and never opens the database.
struct JobActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// When the clock would have read 0:00, so the timer counts on its own.
        var clockZero: Date
        /// nil once every step is checked off.
        var nextStep: String?
        var stepsDone: Int
        var stepsTotal: Int
    }

    var jobId: String
    var workOrder: String
    var title: String
    var unit: String
    var isEmergency: Bool
}
