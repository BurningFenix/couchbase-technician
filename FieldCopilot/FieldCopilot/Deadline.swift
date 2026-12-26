import Foundation

/// Runs `operation` and gives up after `seconds`, throwing `timeoutError`.
///
/// A task group can't do this on its own: it waits for every child before
/// returning, so a call that ignores cancellation (a stalled model daemon,
/// a model loader that hangs) would hold the caller forever even after the
/// watchdog fired. Here the operation runs in its own task and the caller is
/// resumed by whichever finishes first: the operation, the deadline, or
/// cancellation of the caller. The loser is cancelled and left to wind down.
func withDeadline<T: Sendable>(
    seconds: Double,
    timeoutError: any Error,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let race = DeadlineRace<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.install(continuation)
            race.track(Task {
                do { race.finish(.success(try await operation())) } catch { race.finish(.failure(error)) }
            })
            race.track(Task {
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { race.finish(.failure(timeoutError)) }
            })
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

/// Resumes the continuation exactly once, whichever side finishes first,
/// even if that happens before the continuation is installed.
private final class DeadlineRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var early: Result<T, any Error>?
    private var finished = false
    private var tasks: [Task<Void, Never>] = []

    func install(_ continuation: CheckedContinuation<T, any Error>) {
        lock.lock()
        if let early {
            lock.unlock()
            continuation.resume(with: early)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func track(_ task: Task<Void, Never>) {
        lock.lock()
        let cancelNow = finished
        if !cancelNow { tasks.append(task) }
        lock.unlock()
        if cancelNow { task.cancel() }
    }

    func finish(_ result: Result<T, any Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil { early = result }
        let losers = tasks
        tasks = []
        lock.unlock()
        losers.forEach { $0.cancel() }
        continuation?.resume(with: result)
    }
}
