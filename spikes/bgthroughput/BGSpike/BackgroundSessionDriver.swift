import Foundation
import Synchronization

/// Mode `bgsession`: the transfer runs in the system's nsurlsessiond, out of this process,
/// as 8 ranged download tasks. When a batch finishes, the next starts, so a slow restart while
/// the app is in the background shows up in the log.
final class BackgroundSessionDriver: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    // `session` is set once in init and only read afterwards; the rest is behind Mutex or Atomic.
    static let identifier = "com.halderworks.ferry.bgspike.bg"

    private struct State {
        var inFlight: [Int: Int64] = [:]
        /// Tasks this run created; nsurlsessiond also replays tasks left over from earlier runs.
        var ours: Set<Int> = []
        var completed: Int64 = 0
        var stopped = false
    }

    private let state = Mutex(State())
    private let url: URL
    private let length: Int64
    private let onBytes: @Sendable (Int64) -> Void
    private let onEvent: @Sendable (String) -> Void
    private var session: URLSession!

    init(url: URL, length: Int64, onBytes: @escaping @Sendable (Int64) -> Void, onEvent: @escaping @Sendable (String) -> Void) {
        self.url = url
        self.length = length
        self.onBytes = onBytes
        self.onEvent = onEvent
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.httpMaximumConnectionsPerHost = 8
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    /// Cancels tasks a previous run left in nsurlsessiond, then starts this run's first batch.
    func start() {
        session.getAllTasks { [self] tasks in
            tasks.forEach { $0.cancel() }
            onEvent("cancelled-stale tasks=\(tasks.count)")
            startBatch()
        }
    }

    func startBatch() {
        let count: Int64 = 8
        let size = length / count
        for index in 0..<count {
            let start = index * size
            let end = index == count - 1 ? length - 1 : start + size - 1
            var request = URLRequest(url: url)
            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
            let task = session.downloadTask(with: request)
            state.withLock { _ = $0.ours.insert(task.taskIdentifier) }
            task.resume()
        }
        onEvent("batch-started")
    }

    /// Asks nsurlsessiond for progress made while this process was suspended.
    func refresh(then completion: (@Sendable () -> Void)? = nil) {
        session.getAllTasks { [self] tasks in
            let total = state.withLock { state in
                for task in tasks where task.state == .running && state.ours.contains(task.taskIdentifier) {
                    state.inFlight[task.taskIdentifier] = task.countOfBytesReceived
                }
                return state.completed + state.inFlight.values.reduce(0, +)
            }
            // Bytes first, so the event row logs the refreshed total.
            onBytes(total)
            onEvent("refresh tasks=\(tasks.count)")
            completion?()
        }
    }

    func cancel() {
        state.withLock { $0.stopped = true }
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = state.withLock { state -> Int64? in
            guard state.ours.contains(downloadTask.taskIdentifier) else { return nil }
            state.inFlight[downloadTask.taskIdentifier] = totalBytesWritten
            return state.completed + state.inFlight.values.reduce(0, +)
        }
        if let total { onBytes(total) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The bytes are only measured, never kept.
        try? FileManager.default.removeItem(at: location)
        let outcome = state.withLock { state -> (Bool, Int64)? in
            guard state.ours.contains(downloadTask.taskIdentifier) else { return nil }
            // The final didWriteData may never arrive for a task that finished while this process
            // was suspended, so countOfBytesReceived is the authority here.
            state.inFlight.removeValue(forKey: downloadTask.taskIdentifier)
            state.completed += downloadTask.countOfBytesReceived
            return (state.inFlight.isEmpty && !state.stopped, state.completed + state.inFlight.values.reduce(0, +))
        }
        guard let (next, total) = outcome else { return }
        onBytes(total)
        if next {
            onEvent("batch-complete")
            startBatch()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, (error as? URLError)?.code != .cancelled {
            onEvent("task-error \(error.localizedDescription)")
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        onEvent("finish-events")
        DispatchQueue.main.async {
            BackgroundEvents.completion?()
            BackgroundEvents.completion = nil
        }
    }
}

/// The completion handler the system passes when it relaunches the app for session events.
@MainActor
enum BackgroundEvents {
    static var completion: (() -> Void)?
}
