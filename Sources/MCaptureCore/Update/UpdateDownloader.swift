import CryptoKit
import Foundation

/// 안내 파일과 묶음 받기. 시간과 크기를 모두 제한하고 http는 허용했을 때만 받는다
struct UpdateDownloader: Sendable {
    /// 안내 파일의 크기 상한
    static let maxManifestBytes: UInt64 = 1024 * 1024

    let options: UpdateOptions
    /// 요청마다 새 구성을 만든다. 테스트에서 가짜 `URLProtocol`을 끼운다
    let makeConfiguration: @Sendable () -> URLSessionConfiguration

    /// 캐시·쿠키·저장된 자격 증명을 쓰지 않는 구성
    @Sendable static func privateConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        return configuration
    }

    /// 안내 파일을 메모리로 받는다
    func fetchManifest() async throws -> Data {
        let sink = MemorySink(limit: Self.maxManifestBytes)
        return try await get(options.manifestURL, timeout: options.checkTimeout, into: sink).data
    }

    /// 묶음을 `destination`에 새로 받고 크기와 해시가 안내와 같은지 본다. 안내보다 커지는 순간 그만 받는다
    func fetchArchive(_ release: UpdateRelease, to destination: URL) async throws {
        guard release.size <= options.maxArchiveBytes else {
            throw UpdateError.tooLarge(limit: options.maxArchiveBytes)
        }
        try Data().write(to: destination, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: destination)
        defer { try? file.close() }

        let sink = try await get(
            release.url, timeout: options.downloadTimeout,
            into: ArchiveSink(file: file, expected: release.size)
        )
        guard sink.received == release.size else {
            throw UpdateError.sizeMismatch(expected: release.size, actual: sink.received)
        }
        guard sink.hasher.finalize().hexString == release.sha256.uppercased() else {
            throw UpdateError.hashMismatch
        }
    }

    /// 받아도 되는 주소인지. 처음 주소와 리다이렉트된 주소에 모두 쓴다
    static func isAllowed(_ url: URL, allowsHTTP: Bool) -> Bool {
        switch url.scheme?.lowercased() {
        case "https": true
        case "http": allowsHTTP
        default: false
        }
    }

    /// 요청을 보내고 성공 응답의 본문을 `sink`에 담아 돌려준다. `timeout`은 요청 전체의 시간 제한이다
    private func get<Sink: TransferSink>(_ address: String, timeout: TimeInterval, into sink: Sink) async throws -> Sink {
        guard let url = URL(string: address), Self.isAllowed(url, allowsHTTP: options.allowsHTTP) else {
            throw UpdateError.insecureURL(address)
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(options.userAgent, forHTTPHeaderField: "User-Agent")
        // URLSession이 압축을 몰래 풀면 크기와 해시가 안내와 달라진다
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let configuration = makeConfiguration()
        // timeoutInterval은 무응답 시간만 재므로 조금씩 계속 오는 응답까지 막으려면 전체 시간도 제한해야 한다
        configuration.timeoutIntervalForResource = timeout

        let transfer = Transfer(sink: sink, allowsHTTP: options.allowsHTTP)
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
        // 세션은 무효화할 때까지 delegate를 붙잡는다
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            task.resume()
            return try await transfer.result()
        } onCancel: {
            task.cancel()
        }
    }
}

/// 받은 조각을 담는 곳. 던지면 받기를 멈춘다
private protocol TransferSink: Sendable {
    mutating func receive(_ chunk: Data) throws
}

/// 상한까지 메모리에 담는다
private struct MemorySink: TransferSink {
    let limit: UInt64
    var data = Data()

    mutating func receive(_ chunk: Data) throws {
        guard UInt64(data.count + chunk.count) <= limit else { throw UpdateError.tooLarge(limit: limit) }
        data.append(chunk)
    }
}

/// 안내한 크기까지 파일에 쓰면서 해시를 계산한다
private struct ArchiveSink: TransferSink {
    let file: FileHandle
    let expected: UInt64
    var received: UInt64 = 0
    var hasher = SHA256()

    mutating func receive(_ chunk: Data) throws {
        received += UInt64(chunk.count)
        guard received <= expected else {
            throw UpdateError.sizeMismatch(expected: expected, actual: received)
        }
        hasher.update(data: chunk)
        try file.write(contentsOf: chunk)
    }
}

/// 요청 하나의 진행. `sink`와 `failure`는 세션의 직렬 delegate 큐에서만 만지고,
/// 결과와 기다리는 쪽은 `lock`으로 지킨다
private final class Transfer<Sink: TransferSink>: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let allowsHTTP: Bool
    private var sink: Sink
    /// 우리가 멈춘 이유. 멈춘 뒤에 오는 "취소됨" 오류보다 먼저다
    private var failure: (any Error)?

    private let lock = NSLock()
    private var outcome: Result<Sink, any Error>?
    private var waiter: CheckedContinuation<Sink, any Error>?

    init(sink: Sink, allowsHTTP: Bool) {
        self.sink = sink
        self.allowsHTTP = allowsHTTP
    }

    /// 끝날 때까지 기다린다. 기다리기 전에 이미 끝났으면(곧바로 취소된 경우) 바로 돌려준다
    func result() async throws -> Sink {
        try await withCheckedThrowingContinuation { continuation in
            let finished = lock.withLock {
                if outcome == nil { waiter = continuation }
                return outcome
            }
            if let finished { continuation.resume(with: finished) }
        }
    }

    private func stop(_ task: URLSessionTask, _ error: any Error) {
        failure = error
        task.cancel()
    }

    /// http를 허용하지 않으면 리다이렉트로 http에 가는 것도 막는다
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if let url = request.url, UpdateDownloader.isAllowed(url, allowsHTTP: allowsHTTP) {
            completionHandler(request)
        } else {
            stop(task, UpdateError.network("허용하지 않는 주소로 리다이렉트되어 멈췄습니다"))
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard failure == nil else { return completionHandler(.cancel) }
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            failure = UpdateError.network("HTTP 응답이 아닙니다")
            return completionHandler(.cancel)
        }
        guard (200..<300).contains(status) else {
            failure = UpdateError.status(status)
            return completionHandler(.cancel)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            try sink.receive(data)
        } catch {
            stop(dataTask, error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let result: Result<Sink, any Error> = if let failure {
            .failure(failure)
        } else if let error {
            .failure(Self.network(error))
        } else {
            .success(sink)
        }
        let waiting = lock.withLock {
            outcome = result
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(with: result)
    }

    /// 통신 오류. 리다이렉트된 주소에는 임시 접근 서명이 들어 있을 수 있어 주소가 든 userInfo를 버린다
    private static func network(_ error: any Error) -> UpdateError {
        let error = error as NSError
        return .network("\(error.domain) \(error.code): \(error.localizedDescription)")
    }
}

extension SHA256Digest {
    /// 대문자 16진수
    var hexString: String {
        map { String(format: "%02X", $0) }.joined()
    }
}
