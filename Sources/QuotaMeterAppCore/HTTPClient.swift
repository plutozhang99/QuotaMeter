import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HTTPResponse: Sendable {
    public var data: Data
    public var response: HTTPURLResponse
    public init(data: Data, response: HTTPURLResponse) { self.data = data; self.response = response }
}

public protocol HTTPClient: Sendable {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse
}

public extension HTTPClient {
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        try await send(request, maximumResponseBytes: RequestSafety.maximumResponseBytes)
    }
}

private final class BoundedSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maximumBytes: Int
    private var continuation: CheckedContinuation<HTTPResponse, Error>?
    private var response: HTTPURLResponse?
    private var data = Data()
    private var finished = false
    private var cancellationRequested = false
    private var activeSession: URLSession?
    private var activeTask: URLSessionDataTask?

    init(maximumBytes: Int) { self.maximumBytes = maximumBytes }

    func start(configuration: URLSessionConfiguration, request: URLRequest) async throws -> HTTPResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if cancellationRequested || Task.isCancelled {
                    finished = true; lock.unlock(); continuation.resume(throwing: CancellationError()); return
                }
                self.continuation = continuation
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                let task = session.dataTask(with: request)
                activeSession = session; activeTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: { self.cancel() }
    }

    private func cancel() {
        lock.lock()
        cancellationRequested = true
        guard !finished, let continuation else { lock.unlock(); return }
        finished = true
        self.continuation = nil
        let task = activeTask, session = activeSession
        activeTask = nil; activeSession = nil
        lock.unlock()
        task?.cancel(); session?.invalidateAndCancel()
        continuation.resume(throwing: CancellationError())
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); finish(session: session, result: .failure(HTTPClientError.nonHTTPResponse)); return
        }
        if response.expectedContentLength > Int64(maximumBytes) {
            completionHandler(.cancel); finish(session: session, result: .failure(HTTPClientError.responseTooLarge)); return
        }
        lock.lock(); self.response = http; lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        if data.count > maximumBytes - chunk.count {
            lock.unlock(); dataTask.cancel(); finish(session: session, result: .failure(HTTPClientError.responseTooLarge)); return
        }
        data.append(chunk)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        let response = self.response
        let data = self.data
        lock.unlock()
        if let error { finish(session: session, result: .failure(error)) }
        else if let response { finish(session: session, result: .success(.init(data: data, response: response))) }
        else { finish(session: session, result: .failure(HTTPClientError.nonHTTPResponse)) }
    }

    private func finish(session: URLSession, result: Result<HTTPResponse, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        activeTask = nil; activeSession = nil
        lock.unlock()
        session.invalidateAndCancel()
        continuation?.resume(with: result)
    }
}

public struct URLSessionHTTPClient: HTTPClient {
    private let configuration: URLSessionConfiguration

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        let copied = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        copied.httpShouldSetCookies = false
        copied.httpCookieAcceptPolicy = .never
        copied.httpCookieStorage = nil
        copied.urlCredentialStorage = nil
        copied.httpMaximumConnectionsPerHost = 2
        let prohibited = Set(["authorization", "cookie", "host", "content-length", "transfer-encoding", "connection", "proxy-authorization"])
        if let headers = copied.httpAdditionalHeaders as? [String: Any] {
            copied.httpAdditionalHeaders = headers.filter { !prohibited.contains($0.key.lowercased()) }
        }
        self.configuration = copied
    }

    public func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
        guard maximumResponseBytes > 0 else { throw HTTPClientError.responseTooLarge }
        return try await BoundedSessionDelegate(maximumBytes: maximumResponseBytes).start(configuration: configuration, request: request)
    }
}

public enum HTTPClientError: Error, Equatable, Sendable, CustomStringConvertible {
    case nonHTTPResponse, responseTooLarge
    public var description: String { self == .responseTooLarge ? "Response exceeded size limit" : "Non-HTTP response" }
}
