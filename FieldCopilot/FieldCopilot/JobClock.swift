import ActivityKit
import Foundation
import Observation

/// The tech's time clock: one job at a time, shared by the job screen, Siri
/// and the Lock Screen. It keeps running while the tech is on another screen
/// or the phone is locked, and is remembered if iOS closes the app.
@Observable
@MainActor
final class JobClock {
    static let shared = JobClock()

    private(set) var jobId: String?
    /// When the clock would have read 0:00: the time on site is always "now
    /// minus zero", so there is nothing to add up and nothing to lose.
    private(set) var zero: Date?

    @ObservationIgnored private var ticker: Task<Void, Never>?
    private var db: DatabaseManager { .shared }

    private static let jobKey = "clock.jobId"
    private static let zeroKey = "clock.zero"
    private static let savedKey = "clock.savedAt"

    private init() {
        jobId = UserDefaults.standard.string(forKey: Self.jobKey)
        zero = UserDefaults.standard.object(forKey: Self.zeroKey) as? Date
    }

    func isRunning(_ id: String) -> Bool { jobId == id && zero != nil }

    /// Time on site, running or not.
    func seconds(for job: Job, at now: Date = .now) -> Int {
        guard isRunning(job.id), let zero else { return job.clockSeconds }
        return max(0, Int(now.timeIntervalSince(zero)))
    }

    func clockIn(_ job: Job) {
        guard !isRunning(job.id) else { return }
        clockOut()
        jobId = job.id
        zero = Date.now.addingTimeInterval(-Double(job.clockSeconds))
        remember()
        startTicker()
        JobActivity.start()
    }

    /// Stops the clock and saves the time. With an id, only if that job is
    /// the one running.
    func clockOut(_ id: String? = nil) {
        guard let jobId, id == nil || id == jobId else { return }
        save()
        stop()
    }

    /// Stops without saving (the demo was reset, or the job is gone).
    func stop() {
        ticker?.cancel()
        ticker = nil
        jobId = nil
        zero = nil
        remember()
        JobActivity.end()
    }

    /// Picks the clock up again after a relaunch, once the database is open.
    func resume() {
        guard let jobId, zero != nil, ticker == nil else { return }
        guard !isForgotten, let job = try? db.job(id: jobId), job.status != "Completed" else { return stop() }
        startTicker()
        JobActivity.start()
    }

    /// Left running overnight. The time stays as it was last saved, so the
    /// night isn't billed. The clock saves every 15 seconds while the app is
    /// running, so a gap this long means nobody was using it.
    private var isForgotten: Bool {
        let lastSaved = UserDefaults.standard.object(forKey: Self.savedKey) as? Date ?? .distantPast
        return Date.now.timeIntervalSince(lastSaved) > 12 * 3600
    }

    /// Writes the time on site to the work order.
    private func save() {
        guard !isForgotten, let jobId, var job = try? db.job(id: jobId) else { return }
        job.clockSeconds = max(job.clockSeconds, seconds(for: job))
        do {
            try db.saveJob(job)
            UserDefaults.standard.set(Date.now, forKey: Self.savedKey)
        } catch {
            print("[JobClock] Saving the time failed: \(error)")
        }
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, !Task.isCancelled, let id = self.jobId else { return }
                // Forgotten, or completed or removed elsewhere (the Mac).
                guard !self.isForgotten, let job = try? self.db.job(id: id), job.status != "Completed" else { return self.stop() }
                self.save()
            }
        }
    }

    private func remember() {
        UserDefaults.standard.set(jobId, forKey: Self.jobKey)
        UserDefaults.standard.set(zero, forKey: Self.zeroKey)
        UserDefaults.standard.set(jobId == nil ? nil : Date.now, forKey: Self.savedKey)
    }
}

/// The clocked-in job's Live Activity. While it is showing, Siri AI treats
/// the app as active, so the tech can ask "what's the next step?" with the
/// phone locked and without saying the app's name (iOS 27.3).
@MainActor
enum JobActivity {
    private typealias JobLiveActivity = Activity<JobActivityAttributes>

    /// Called at clock-in. Later changes only update it, so a tech who
    /// swipes it away doesn't get it back every few seconds.
    static func start() {
        guard let (job, state) = current(), ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if JobLiveActivity.activities.contains(where: { $0.attributes.jobId == job.id }) { return update() }
        do {
            _ = try JobLiveActivity.request(
                attributes: JobActivityAttributes(jobId: job.id, workOrder: job.workOrderNumber, title: job.title,
                                                  unit: "\(job.assetName) \(job.assetTag)",
                                                  isEmergency: job.priority == "Emergency"),
                content: ActivityContent(state: state, staleDate: nil))
        } catch {
            print("[JobActivity] Didn't start: \(error)")
        }
    }

    /// Follows the checklist. Safe to call after any work-order change.
    static func update() {
        guard let (job, state) = current() else { return end() }
        for activity in JobLiveActivity.activities where activity.attributes.jobId == job.id {
            let shown = activity.content.state
            // The zero point drifts by a fraction of a second between saves.
            let same = shown.nextStep == state.nextStep && shown.stepsDone == state.stepsDone
                && shown.stepsTotal == state.stepsTotal && abs(shown.clockZero.timeIntervalSince(state.clockZero)) < 2
            if !same {
                let id = activity.id
                Task { await push(state, to: id) }
            }
        }
    }

    static func end() {
        let ids = JobLiveActivity.activities.map(\.id)
        guard !ids.isEmpty else { return }
        Task { await close(ids) }
    }

    // `Activity` isn't Sendable, so these look it up again by id.
    private nonisolated static func push(_ state: JobActivityAttributes.ContentState, to id: String) async {
        for activity in Activity<JobActivityAttributes>.activities where activity.id == id {
            await activity.update(ActivityContent(state: state, staleDate: nil))
        }
    }

    private nonisolated static func close(_ ids: [String]) async {
        for activity in Activity<JobActivityAttributes>.activities where ids.contains(activity.id) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private static func current() -> (Job, JobActivityAttributes.ContentState)? {
        guard let id = JobClock.shared.jobId, let zero = JobClock.shared.zero,
              let job = try? DatabaseManager.shared.job(id: id) else { return nil }
        return (job, .init(clockZero: zero, nextStep: job.nextStep?.text,
                           stepsDone: job.doneSteps.count, stepsTotal: job.steps.count))
    }
}

extension Job {
    var isOpen: Bool { status != "Completed" }

    /// Checked-off steps that still exist (steps can change through sync).
    var doneSteps: Set<Int> { Set(stepsDone).filter(steps.indices.contains) }

    /// The first step not checked off, counted from 1.
    var nextStep: (number: Int, text: String)? {
        steps.indices.first { !doneSteps.contains($0) }.map { ($0 + 1, steps[$0]) }
    }
}
