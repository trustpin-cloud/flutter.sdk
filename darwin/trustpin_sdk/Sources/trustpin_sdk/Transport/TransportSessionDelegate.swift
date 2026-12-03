import Foundation

/// The transport's session delegate, behind the SDK's forwarding delegate
/// (`TrustPin.makeURLSessionDelegate(forwardingTo:)`), which answers every
/// server-trust challenge itself and forwards the rest here. It routes each
/// callback to its `TransportRequest` by task, and applies the redirect
/// policy. No metrics, no challenge handling, no caching.
///
/// The forwarding delegate calls the redirect method from a `Task`, after
/// applying `redirectedRequest(_:)`, so callbacks arrive on the session's
/// delegate queue and elsewhere: the table is guarded by `lock`.
final class TransportSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {

    private let lock = NSLock()
    private var requests: [Int: TransportRequest] = [:]

    /// Routes `task`'s callbacks to `request`. Call before resuming the task.
    func register(_ request: TransportRequest, for task: URLSessionTask) {
        lock.lock()
        requests[task.taskIdentifier] = request
        lock.unlock()
    }

    func unregister(_ task: URLSessionTask) {
        lock.lock()
        requests[task.taskIdentifier] = nil
        lock.unlock()
    }

    private func request(for task: URLSessionTask) -> TransportRequest? {
        lock.lock()
        defer { lock.unlock() }
        return requests[task.taskIdentifier]
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let request = request(for: dataTask) else {
            // Not ours: never deliver anything for it.
            completionHandler(.cancel)
            return
        }
        completionHandler(request.receive(response: response) ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        request(for: dataTask)?.receive(data: data, task: dataTask)
    }

    // MARK: URLSessionTaskDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let request = request(for: task) else { return }
        unregister(task)
        request.complete(error: error, task: task)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let request = request(for: task) else {
            task.cancel()
            completionHandler(nil)
            return
        }
        let decision = request.redirect(response: response, proposed: newRequest)
        if decision.failed {
            // The request already failed and the task is cancelled: the
            // redirect response is not delivered and nothing is sent to the
            // new location.
            task.cancel()
        }
        completionHandler(decision.next)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void) {
        guard let request = request(for: task) else {
            task.cancel()
            completionHandler(nil)
            return
        }
        let stream = request.bodyStream()
        if stream == nil { task.cancel() }
        completionHandler(stream)
    }
}
