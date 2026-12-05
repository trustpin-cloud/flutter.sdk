import Foundation

/// The session-level delegate behind the SDK's forwarding delegate
/// (`TrustPin.makeURLSessionDelegate(forwardingTo:)`), which answers every
/// server-trust challenge itself. Every transport task has its own task
/// delegate (`TransportTaskDelegate`), so nothing reaches this one: it exists
/// because the forwarding delegate needs a delegate to forward to.
final class TransportSessionDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {}

/// One request's task delegate, passed to `URLSession.bytes(for:delegate:)`
/// behind the SDK's forwarding delegate, which answers the task's
/// server-trust challenges and adds the attestation headers per redirect hop
/// before forwarding the redirect here. It applies the redirect policy and
/// hands out the streamed request body. No metrics, no challenge handling, no
/// caching.
///
/// The forwarding delegate calls the redirect method from a `Task`, so
/// callbacks arrive on the session's delegate queue and elsewhere; the
/// request guards its own state.
final class TransportTaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {

    private let request: TransportRequest

    init(_ request: TransportRequest) {
        self.request = request
    }

    /// The task exists (iOS 16, macOS 13 and later): bound at once, so a
    /// cancel reaches it before the response head.
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        if !request.bind(task) { task.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let decision = request.redirect(response: response, proposed: newRequest)
        if decision.failed {
            // The request already failed and the task is cancelled: the
            // redirect response is not delivered and nothing is sent to the
            // new location.
            task.cancel()
        }
        completionHandler(decision.next)
    }

    /// A second body is asked for only to send the request again (a 307 or
    /// 308 redirect, a retry): the streamed body was handed out with the
    /// request, so this fails the request with `BODY_NOT_REPLAYABLE`.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void) {
        let stream = request.bodyStream()
        if stream == nil { task.cancel() }
        completionHandler(stream)
    }
}

/// A request's task delegate on its way into the `Task` that starts it.
/// `@unchecked Sendable`: URLSession takes it once and calls it from its
/// own queues; it is never touched here after that.
struct TransportTaskDelegateBox: @unchecked Sendable {
    let delegate: any URLSessionTaskDelegate

    init(_ delegate: any URLSessionTaskDelegate) {
        self.delegate = delegate
    }
}
