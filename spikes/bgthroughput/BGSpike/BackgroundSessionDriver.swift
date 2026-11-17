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

    func startBatch() {
        let count: Int64 = 8
        let size = length / count
        for index in 0..<count {
            let start = index * size
            let end = index == count - 1 ? length - 1 : start + size - 1
            var request = URLRequest(url: url)
            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
            session.downloadTask(with: request).resume()
        }
        onEvent("batch-started")
    }

    /// Asks nsurlsessiond for progress made while this process was suspended.
    func refresh() {
        session.getAllTasks { [self] tasks in
            let total = state.withLock { state in
                for task in tasks where task.state == .running {
                    state.inFlight[task.taskIdentifier] = task.countOfBytesReceived
                }
                return state.completed + state.inFlight.values.reduce(0, +)
            }
            // Bytes first, so the event row logs the refreshed total.
            onBytes(total)
            onEvent("refresh tasks=\(tasks.count)")
        }
    }

    func cancel() {
        state.withLock { $0.stopped = true }
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let total = state.withLock { state in
            state.inFlight[downloadTask.taskIdentifier] = totalBytesWritten
            return state.completed + state.inFlight.values.reduce(0, +)
        }
        onBytes(total)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The bytes are only measured, never kept.
        try? FileManager.default.removeItem(at: location)
        let next = state.withLock { state -> Bool in
            state.completed += state.inFlight.removeValue(forKey: downloadTask.taskIdentifier) ?? downloadTask.countOfBytesReceived
            return state.inFlight.isEmpty && !state.stopped
        }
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
