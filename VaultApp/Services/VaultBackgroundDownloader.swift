import Foundation
import UIKit

/// Download transport that survives leaving the app.
///
/// Media fetches previously ran on `URLSession.shared`, protected only by a
/// single `beginBackgroundTask` in the import path — roughly thirty seconds of
/// grace. A large album or video import that got backgrounded mid-transfer
/// simply died. A background `URLSessionConfiguration` hands the transfer to
/// the system instead, so it continues while Context is suspended and can even
/// relaunch the app on completion.
///
/// The session is a singleton because iOS permits exactly one session per
/// background identifier per process.
final class VaultBackgroundDownloader: NSObject, @unchecked Sendable {
    static let shared = VaultBackgroundDownloader()

    static let sessionIdentifier = "com.bryce.vault.background-downloads"

    struct Completion: Sendable {
        let fileURL: URL
        let response: HTTPURLResponse?
    }

    private enum Waiter {
        case pending(CheckedContinuation<Result<Completion, Error>, Never>)
    }

    private let lock = NSLock()
    private var waiters: [Int: CheckedContinuation<Result<Completion, Error>, Never>] = [:]
    /// Set by the app delegate when iOS relaunches us to finish transfers.
    private var systemCompletionHandler: (() -> Void)?

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.allowsCellularAccess = true
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForResource = 60 * 60 * 6
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// Starts the session early so iOS can reattach any transfers that
    /// outlived the previous launch.
    func activate() {
        _ = session
    }

    func setSystemCompletionHandler(_ handler: @escaping () -> Void) {
        lock.lock()
        systemCompletionHandler = handler
        lock.unlock()
    }

    /// Downloads `request` using the background session. The returned file
    /// lives in a caller-owned temporary directory.
    func download(_ request: URLRequest) async -> Result<Completion, Error> {
        let task = session.downloadTask(with: request)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                waiters[task.taskIdentifier] = continuation
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func finish(taskIdentifier: Int, with result: Result<Completion, Error>) {
        lock.lock()
        let continuation = waiters.removeValue(forKey: taskIdentifier)
        lock.unlock()
        continuation?.resume(returning: result)
    }
}

extension VaultBackgroundDownloader: URLSessionDownloadDelegate {
    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // The delegate's temporary file is deleted as soon as this method
        // returns, so it must be moved synchronously.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextDownloads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let response = downloadTask.response as? HTTPURLResponse
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let suggested = downloadTask.response?.suggestedFilename ?? "download"
            let destination = directory.appendingPathComponent(suggested)
            try FileManager.default.moveItem(at: location, to: destination)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: destination.path
            )
            finish(
                taskIdentifier: downloadTask.taskIdentifier,
                with: .success(Completion(fileURL: destination, response: response))
            )
        } catch {
            try? FileManager.default.removeItem(at: directory)
            finish(taskIdentifier: downloadTask.taskIdentifier, with: .failure(error))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return } // Success is handled above.
        finish(taskIdentifier: task.taskIdentifier, with: .failure(error))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = systemCompletionHandler
        systemCompletionHandler = nil
        lock.unlock()
        guard let handler else { return }
        Task { @MainActor in handler() }
    }
}
