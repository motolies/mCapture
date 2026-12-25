import CryptoKit
import Foundation
import Testing
@testable import MCaptureCore

private let certificate = Data("test certificate".utf8)
private let identifier = "com.example.sample"
private let platform = "darwin-aarch64"

/// 가짜 실행기나 서버가 예상하지 못한 요청을 받았다
private struct Unexpected: Error {
    let what: String
}

/// `codesign`·`plutil`의 답만 정하고 `tar`·`touch`는 실제로 실행한다
private struct FakeRunner: CommandRunner {
    /// `codesign --verify`의 종료 코드
    var verify: Int32 = 0
    var certificate = MCaptureCoreTests.certificate
    var version = "1.1.0"
    /// 검증을 마친 순간 새 번들을 없애 둘째 이름 바꾸기를 실패시킨다
    var losesNewBundle = false

    func run(_ program: String, _ arguments: [String]) throws -> CommandOutput {
        switch (program, arguments[0]) {
        case ("/usr/bin/tar", _), ("/usr/bin/touch", _):
            return try SystemCommandRunner().run(program, arguments)
        case ("/usr/bin/codesign", "--verify"):
            let sha1 = String(repeating: "A", count: 40)
            let requirement = "-R=identifier \"\(identifier)\" and certificate leaf = H\"\(sha1)\""
            guard arguments.count == 5, Array(arguments[1...3]) == ["--deep", "--strict", requirement] else { break }
            return CommandOutput(code: verify)
        case ("/usr/bin/codesign", "--display"):
            let option = "--extract-certificates="
            guard arguments.count == 3, arguments[1].hasPrefix(option) else { break }
            try certificate.write(to: URL(filePath: arguments[1].dropFirst(option.count) + "0"))
            return CommandOutput(code: 0)
        case ("/usr/bin/plutil", "-extract"):
            guard arguments.count == 6, Array(arguments[2...4]) == ["raw", "-o", "-"] else { break }
            if arguments[1] == "CFBundleIdentifier" { return CommandOutput(code: 0, stdout: identifier) }
            guard arguments[1] == "CFBundleShortVersionString" else { break }
            if losesNewBundle {
                let plist = URL(filePath: arguments[5])
                try FileManager.default.removeItem(at: plist.deletingLastPathComponent().deletingLastPathComponent())
            }
            return CommandOutput(code: 0, stdout: version + "\n")
        default: break
        }
        throw Unexpected(what: "\(program) \(arguments)")
    }
}

/// 가짜 서버의 답
private enum Reply {
    case body(Data)
    case status(Int)
    case redirect(String)
    /// 멈출 때까지 조각을 계속 보낸다
    case endless(chunk: Data)
    /// 답하지 않는다
    case silence
    case failure(NSError)
}

/// 주소마다 정해 둔 답을 주는 가짜 서버. 테스트가 동시에 돌므로 호스트 이름으로 서로 나눈다
private final class StubServer: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: Reply] = [:]
    nonisolated(unsafe) private static var requests: [URLRequest] = []

    private let stopLock = NSLock()
    private var stopped = false

    static func set(_ url: String, _ reply: Reply) {
        lock.withLock { replies[url] = reply }
    }

    /// 이 주소로 온 요청들
    static func requests(to url: String) -> [URLRequest] {
        lock.withLock { requests.filter { $0.url?.absoluteString == url } }
    }

    @Sendable static func configuration() -> URLSessionConfiguration {
        let configuration = UpdateDownloader.privateConfiguration()
        configuration.protocolClasses = [StubServer.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { stopLock.withLock { stopped = true } }

    override func startLoading() {
        let url = request.url!
        let reply = Self.lock.withLock {
            Self.requests.append(request)
            return Self.replies[url.absoluteString] ?? .status(404)
        }
        switch reply {
        case let .body(data):
            respond(url, 200)
            // 여러 조각으로 나눠 보낸다
            let half = data.count / 2
            client?.urlProtocol(self, didLoad: data.prefix(half))
            client?.urlProtocol(self, didLoad: data.dropFirst(half))
            client?.urlProtocolDidFinishLoading(self)
        case let .status(code):
            respond(url, code)
            client?.urlProtocolDidFinishLoading(self)
        case let .redirect(target):
            let response = HTTPURLResponse(
                url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: response)
        case let .endless(chunk):
            respond(url, 200)
            Thread.detachNewThread { [self] in
                while !stopLock.withLock({ stopped }) {
                    client?.urlProtocol(self, didLoad: chunk)
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
        case .silence: break
        case let .failure(error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func respond(_ url: URL, _ status: Int) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }
}

/// 테스트가 끝나면 지워지는 임시 폴더
final class UpdateTestFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "mcapture-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    var entries: [String] {
        get throws { try FileManager.default.contentsOfDirectory(atPath: url.path) }
    }
}

/// 파일 하나짜리 앱을 만든다
private func writeApp(_ app: URL, _ text: String) throws {
    let contents = app.appending(path: "Contents")
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: contents.appending(path: "data"))
}

/// `fill`이 채운 폴더를 묶는다
private func pack(_ fill: (URL) throws -> Void) throws -> Data {
    let folder = try UpdateTestFolder()
    let source = folder.url.appending(path: "source")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    try fill(source)
    let archive = folder.url.appending(path: "a.tar.gz")
    let names = try FileManager.default.contentsOfDirectory(atPath: source.path)
    let output = try SystemCommandRunner().run(
        "/usr/bin/tar", ["--no-mac-metadata", "-czf", archive.path, "-C", source.path] + names
    )
    try #require(output.succeeded, "\(output.stderr)")
    return try Data(contentsOf: archive)
}

/// 설치된 앱과 업데이트 서버
private struct Case {
    let folder: UpdateTestFolder
    let archive: Data
    private let host = "http://\(UUID().uuidString.lowercased()).test"

    /// 새 앱 하나가 든 올바른 묶음
    init() throws {
        try self.init(archive: pack { try writeApp($0.appending(path: "Sample.app"), "new") })
    }

    /// 주어진 묶음을 내놓는 서버와 설치된 앱
    init(archive: Data) throws {
        folder = try UpdateTestFolder()
        self.archive = archive
        try writeApp(bundle, "old")
    }

    var bundle: URL { folder.url.appending(path: "Sample.app") }
    var manifestURL: String { host + "/latest.json" }
    var archiveURL: String { host + "/a.tar.gz" }

    /// 묶음에 맞는 안내 파일. `asset`으로 묶음 항목의 값을 바꾼다
    func manifest(_ asset: [String: Any] = [:]) throws -> Data {
        let valid: [String: Any] = [
            "url": archiveURL, "sha256": SHA256.hash(data: archive).hexString.lowercased(), "size": archive.count,
        ]
        return try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "version": "1.1.0", "notes": "- 변경",
            "platforms": [platform: valid.merging(asset) { $1 }],
        ] as [String: Any])
    }

    /// 가짜 서버를 보는 기본 설정
    func options(_ change: (inout UpdateOptions) -> Void = { _ in }) -> UpdateOptions {
        var options = UpdateOptions(
            manifestURL: manifestURL, platform: platform, currentVersion: SemanticVersion(1, 0, 0), bundle: bundle,
            signer: UpdateSigner(
                sha1: String(repeating: "a", count: 40), sha256: SHA256.hash(data: certificate).hexString
            )!,
            userAgent: "test", allowsHTTP: true, checkTimeout: 10, downloadTimeout: 10, maxArchiveBytes: 1024 * 1024
        )
        change(&options)
        return options
    }

    func updater(_ options: UpdateOptions, _ runner: FakeRunner = FakeRunner()) -> AppUpdater {
        AppUpdater(options: options, runner: runner, makeConfiguration: StubServer.configuration)
    }

    /// 안내 파일과 묶음을 서버에 올린다
    func serve(_ manifest: Data? = nil) throws {
        StubServer.set(manifestURL, .body(try manifest ?? self.manifest()))
        StubServer.set(archiveURL, .body(archive))
    }

    /// 확인해서 새 버전이면 설치한다. 설치했는지를 돌려준다
    func run(_ options: UpdateOptions? = nil, _ runner: FakeRunner = FakeRunner()) async throws(UpdateError) -> Bool {
        let updater = updater(options ?? self.options(), runner)
        guard let release = try await updater.check() else { return false }
        try await updater.install(release)
        return true
    }

    /// 실패해야 하는 실행의 오류
    func failure(_ options: UpdateOptions? = nil, _ runner: FakeRunner = FakeRunner()) async throws -> UpdateError {
        try #require(await #expect(throws: UpdateError.self) { try await run(options, runner) })
    }

    /// 설치된 앱의 내용이 `text`이고 옆에 임시 폴더가 남지 않았는지 본다
    func expectInstalled(_ text: String, _ location: SourceLocation = #_sourceLocation) throws {
        let data = try String(contentsOf: bundle.appending(path: "Contents/data"), encoding: .utf8)
        #expect(data == text, sourceLocation: location)
        #expect(try folder.entries == ["Sample.app"], sourceLocation: location)
    }
}

/// 확인 → 받기 → 풀기 → 검증 → 교체 전체 흐름. `codesign`·`plutil`과 서버만 가짜이고 URLSession·`tar`·파일은 실제다
@Suite("UpdateFlow")
struct UpdateFlowTests {
    @Test func 검증을_통과한_새_번들로_바꾸고_임시_폴더를_남기지_않는다() async throws {
        let sample = try Case()
        try sample.serve()
        #expect(try await sample.run())
        try sample.expectInstalled("new")
        let request = try #require(StubServer.requests(to: sample.archiveURL).first)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "test")
    }

    @Test(arguments: [SemanticVersion(1, 1, 0), SemanticVersion(1, 10, 0)])
    func 지금_버전과_같거나_낮으면_받지_않는다(current: SemanticVersion) async throws {
        let sample = try Case()
        try sample.serve()
        #expect(try await !sample.run(sample.options { $0.currentVersion = current }))
        #expect(StubServer.requests(to: sample.archiveURL).isEmpty)
        try sample.expectInstalled("old")
    }

    @Test func 서명이나_인증서가_다르면_설치된_번들을_그대로_둔다() async throws {
        // 1: 깨진 서명, 3: 다른 식별자·서명 주체, 마지막은 SHA-256이 다른 인증서
        for runner in [FakeRunner(verify: 1), FakeRunner(verify: 3), FakeRunner(certificate: Data("other".utf8))] {
            let sample = try Case()
            try sample.serve()
            let error = try await sample.failure(nil, runner)
            guard case .signature = error else { Issue.record("\(error)"); continue }
            try sample.expectInstalled("old")
        }
    }

    @Test(arguments: ["1.2.0", "0.9.0", "1.1.0-rc.1"])
    func 번들의_버전이_안내와_다르면_설치된_번들을_그대로_둔다(version: String) async throws {
        let sample = try Case()
        try sample.serve()
        let error = try await sample.failure(nil, FakeRunner(version: version))
        guard case .version(expected: "1.1.0", found: version, current: "1.0.0") = error else {
            Issue.record("\(error)")
            return
        }
        try sample.expectInstalled("old")
    }

    @Test func 확인을_거치지_않아도_지금보다_높지_않은_버전은_설치하지_않는다() async throws {
        let sample = try Case()
        try sample.serve()
        let release = try #require(try await sample.updater(sample.options()).check())
        let updater = sample.updater(sample.options { $0.currentVersion = release.version })
        let error = await #expect(throws: UpdateError.self) { try await updater.install(release) }
        guard case .version = error else { Issue.record("\(String(describing: error))"); return }
        try sample.expectInstalled("old")
    }

    @Test func 묶음의_구성이_다르면_풀기에서_멈춘다() async throws {
        let archives = [
            // 최상위 항목이 여럿
            try pack {
                try writeApp($0.appending(path: "Sample.app"), "new")
                try Data("x".utf8).write(to: $0.appending(path: "extra"))
            },
            // 다른 이름
            try pack { try writeApp($0.appending(path: "Other.app"), "new") },
            // 링크
            try pack {
                try FileManager.default.createSymbolicLink(
                    atPath: $0.appending(path: "Sample.app").path, withDestinationPath: "/tmp"
                )
            },
            Data("not an archive".utf8),
        ]
        for archive in archives {
            let sample = try Case(archive: archive)
            try sample.serve()
            let error = try await sample.failure()
            guard case .unpack = error else { Issue.record("\(error)"); continue }
            try sample.expectInstalled("old")
        }
    }

    @Test func 크기나_해시가_안내와_다르거나_상한을_넘으면_풀지_않는다() async throws {
        let archive = try Case().archive
        let size = UInt64(archive.count)

        var sample = try Case(archive: archive)
        try sample.serve(sample.manifest(["sha256": String(repeating: "0", count: 64)]))
        var error = try await sample.failure()
        if case .hashMismatch = error {} else { Issue.record("\(error)") }
        try sample.expectInstalled("old")

        for stated in [size + 1, size - 1] {
            sample = try Case(archive: archive)
            try sample.serve(sample.manifest(["size": stated]))
            error = try await sample.failure()
            if case .sizeMismatch(expected: stated, actual: size) = error {} else { Issue.record("\(error)") }
            try sample.expectInstalled("old")
        }

        sample = try Case(archive: archive)
        try sample.serve()
        error = try await sample.failure(sample.options { $0.maxArchiveBytes = size - 1 })
        if case .tooLarge(limit: size - 1) = error {} else { Issue.record("\(error)") }
        #expect(StubServer.requests(to: sample.archiveURL).isEmpty)
        try sample.expectInstalled("old")
    }

    /// 끝나지 않는 응답이라 멈추지 않으면 시간 초과(통신 실패)가 된다
    @Test func 상한이나_안내한_크기를_넘는_순간_그만_받는다() async throws {
        let sample = try Case()
        let chunk = Data(repeating: 0x20, count: 200 * 1024)
        StubServer.set(sample.manifestURL, .endless(chunk: chunk))
        var error = try await sample.failure()
        if case .tooLarge(limit: 1024 * 1024) = error {} else { Issue.record("\(error)") }

        try sample.serve()
        StubServer.set(sample.archiveURL, .endless(chunk: chunk))
        error = try await sample.failure()
        if case .sizeMismatch = error {} else { Issue.record("\(error)") }
        try sample.expectInstalled("old")
    }

    @Test func 새_번들을_놓지_못하면_옛_번들을_되돌린다() async throws {
        let sample = try Case()
        try sample.serve()
        let error = try await sample.failure(nil, FakeRunner(losesNewBundle: true))
        if case .replace = error {} else { Issue.record("\(error)") }
        try sample.expectInstalled("old")
    }

    @Test func http는_허용했을_때만_받는다() async throws {
        let sample = try Case()
        try sample.serve()
        let secure = sample.options { $0.allowsHTTP = false }
        var error = try await sample.failure(secure)
        if case .insecureURL = error {} else { Issue.record("\(error)") }

        // 안내 파일 안의 묶음 주소도 본다
        let release = try #require(try await sample.updater(sample.options()).check())
        error = try #require(await #expect(throws: UpdateError.self) {
            try await sample.updater(secure).install(release)
        })
        if case .insecureURL = error {} else { Issue.record("\(error)") }

        for url in ["file:///etc/hosts", "", "latest.json"] {
            error = try await sample.failure(sample.options { $0.manifestURL = url })
            if case .insecureURL(url) = error {} else { Issue.record("\(error)") }
        }
        #expect(StubServer.requests(to: sample.archiveURL).isEmpty)
        try sample.expectInstalled("old")
    }

    @Test func 리다이렉트는_따라가되_http로_가는_것은_막는다() async throws {
        let sample = try Case()
        try sample.serve()
        let start = sample.manifestURL.replacing("http://", with: "https://") + "?start"
        let signed = sample.manifestURL + "?signature=secret"
        StubServer.set(start, .redirect(signed))
        StubServer.set(signed, .body(try sample.manifest()))

        #expect(try await sample.updater(sample.options { $0.manifestURL = start }).check() != nil)
        #expect(StubServer.requests(to: signed).count == 1)

        let error = try await sample.failure(sample.options { $0.manifestURL = start; $0.allowsHTTP = false })
        if case .network = error {} else { Issue.record("\(error)") }
        #expect(!error.description.contains("secret"))
        #expect(StubServer.requests(to: signed).count == 1)
    }

    @Test func 통신_오류의_설명에_주소를_싣지_않는다() async throws {
        let sample = try Case()
        let failing = "https://cdn.test/a?signature=secret"
        StubServer.set(sample.manifestURL, .failure(NSError(domain: NSURLErrorDomain, code: -1004, userInfo: [
            NSURLErrorFailingURLErrorKey: URL(string: failing)!, NSURLErrorFailingURLStringErrorKey: failing,
        ])))
        let error = try await sample.failure()
        if case .network = error {} else { Issue.record("\(error)") }
        #expect(error.description.contains("-1004"))
        #expect(!"\(error)".contains("cdn.test") && !String(reflecting: error).contains("secret"))
    }

    @Test(.timeLimit(.minutes(1))) func 답이_없거나_끝없이_오면_시간_제한에서_멈춘다() async throws {
        let sample = try Case()
        for reply in [Reply.silence, .endless(chunk: Data([0x20]))] {
            StubServer.set(sample.manifestURL, reply)
            let error = try await sample.failure(sample.options { $0.checkTimeout = 1 })
            if case .network = error {} else { Issue.record("\(error)") }
            #expect(error.description.contains("-1001"))
        }
    }

    @Test(.timeLimit(.minutes(1))) func 작업을_취소하면_받기를_멈춘다() async throws {
        let sample = try Case()
        StubServer.set(sample.manifestURL, .silence)
        let updater = sample.updater(sample.options { $0.checkTimeout = 600 })
        // 시작하기 전에 취소한 경우와 받는 중에 취소한 경우
        for delay in [Duration.zero, .milliseconds(200)] {
            let task = Task { try await updater.check() }
            if delay > .zero { try await Task.sleep(for: delay) }
            task.cancel()
            await #expect(throws: UpdateError.self) { try await task.value }
        }
    }

    @Test func 서버_오류와_쓸_수_없는_폴더를_구분해_알린다() async throws {
        let sample = try Case()
        var error = try await sample.failure()
        if case .status(404) = error {} else { Issue.record("\(error)") }

        try sample.serve()
        let missing = sample.folder.url.appending(path: "missing/Sample.app")
        error = try await sample.failure(sample.options { $0.bundle = missing })
        if case .notWritable(missing) = error {} else { Issue.record("\(error)") }
        #expect(StubServer.requests(to: sample.archiveURL).isEmpty)
    }
}
