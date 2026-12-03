import Foundation

/// Downloads files with URLSession download tasks, reporting progress, and moves each to its destination.
final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct Job {
        let destination: URL
        let progress: @Sendable (Int64) -> Void
        let continuation: CheckedContinuation<Void, Error>
        var lastReport = 0.0
        var error: Error?
    }

    private final class TaskBox: @unchecked Sendable {
        var task: URLSessionTask?
    }

    private let lock = NSLock()
    private var jobs: [Int: Job] = [:]
    private var session: URLSession!
    private let headers: [String: String]

    init(headers: [String: String] = [:]) {
        self.headers = headers
        super.init()
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 60 * 60 * 6
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    /// Downloads `url` to `destination`, replacing what is there. `progress` gets the bytes written so far.
    func download(_ url: URL, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try Task.checkCancellation()
        let box = TaskBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                var request = URLRequest(url: url)
                for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
                let task = session.downloadTask(with: request)
                lock.withLock {
                    jobs[task.taskIdentifier] = Job(destination: destination, progress: progress, continuation: continuation)
                    box.task = task
                }
                task.resume()
            }
        } onCancel: {
            self.lock.withLock { box.task }?.cancel()
        }
    }

    func invalidate() {
        session.invalidateAndCancel()
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        let now = Date.timeIntervalSinceReferenceDate
        let report: (@Sendable (Int64) -> Void)? = lock.withLock {
            guard var job = jobs[downloadTask.taskIdentifier], now - job.lastReport > 0.1 else { return nil }
            job.lastReport = now
            jobs[downloadTask.taskIdentifier] = job
            return job.progress
        }
        report?(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let job = lock.withLock({ jobs[downloadTask.taskIdentifier] }) else { return }
        var failure: Error?
        if let response = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(response.statusCode) {
            let hint = response.statusCode == 401 || response.statusCode == 403
                ? " (the repository may need a Hugging Face token: see the README)" : ""
            failure = AppError("HTTP \(response.statusCode) for \(downloadTask.originalRequest?.url?.lastPathComponent ?? "file")\(hint)")
        } else {
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: job.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: job.destination.path) { try fm.removeItem(at: job.destination) }
                try fm.moveItem(at: location, to: job.destination)
            } catch {
                failure = error
            }
        }
        if let failure {
            lock.withLock { jobs[downloadTask.taskIdentifier]?.error = failure }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let job = lock.withLock({ jobs.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let failure = error ?? job.error {
            job.continuation.resume(throwing: failure)
        } else {
            job.continuation.resume()
        }
    }
}
