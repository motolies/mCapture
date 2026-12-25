import Foundation

// 코드 서명으로 검증하는 앱 번들 업데이트. 안내 파일에서 새 버전을 찾아 받고, 받은 번들이 고정한 인증서로 서명됐는지
// 확인한 뒤 설치된 번들과 바꾼다.
//
// 안내 파일(latest.json)과 그 안의 해시·크기는 인증하지 않는다(일찍 실패하기 위한 값). 신뢰는 BundleInstaller가 하는
// 아래 검사에서만 나온다.
//   1. 묶음의 최상위에 설치된 번들과 같은 이름의 .app 폴더 하나만 있다
//   2. codesign이 서명·식별자·인증서 SHA-1을 인정한다
//   3. 꺼낸 서명 인증서의 SHA-256이 고정 값과 같다
//   4. 번들의 버전이 안내와 같고 지금 버전보다 높다
//
// 앱 이름·식별자·주소는 모두 호출하는 쪽이 넘기고(고정 지문 UpdateSigner.pinned만 예외), 화면 문구도 호출하는 쪽이 만든다.

/// 업데이트할 앱과 받을 곳. 앱에서는 `UpdateActivation.options(…)`로 만든다
public struct UpdateOptions: Sendable, Equatable {
    /// 안내 파일(`latest.json`) 주소
    public var manifestURL: String
    /// 안내 파일의 플랫폼 키 (예: `darwin-aarch64`)
    public var platform: String
    /// 지금 실행 중인 버전
    public var currentVersion: SemanticVersion
    /// 바꿀 `.app` 번들. 받은 번들은 이름과 식별자가 이것과 같아야 한다
    public var bundle: URL
    public var signer: UpdateSigner
    public var userAgent: String
    /// http 주소를 받을지. 배포에서는 끄고 로컬 리허설에서만 켠다
    public var allowsHTTP: Bool
    /// 안내 파일 요청 전체의 시간 제한(초)
    public var checkTimeout: TimeInterval
    /// 묶음 요청 전체의 시간 제한(초)
    public var downloadTimeout: TimeInterval
    /// 묶음의 크기 상한(바이트)
    public var maxArchiveBytes: UInt64

    public init(
        manifestURL: String, platform: String, currentVersion: SemanticVersion, bundle: URL, signer: UpdateSigner,
        userAgent: String, allowsHTTP: Bool, checkTimeout: TimeInterval, downloadTimeout: TimeInterval,
        maxArchiveBytes: UInt64
    ) {
        self.manifestURL = manifestURL
        self.platform = platform
        self.currentVersion = currentVersion
        self.bundle = bundle
        self.signer = signer
        self.userAgent = userAgent
        self.allowsHTTP = allowsHTTP
        self.checkTimeout = checkTimeout
        self.downloadTimeout = downloadTimeout
        self.maxArchiveBytes = maxArchiveBytes
    }
}

/// 앱 하나의 업데이트를 확인하고 설치한다
/// 확인·설치를 한 번에 하나만 돌리는 것은 부르는 쪽의 책임이다 (자동 확인과 수동 확인이 겹칠 수 있다)
public struct AppUpdater: Sendable {
    private let options: UpdateOptions
    private let runner: any CommandRunner
    private let downloader: UpdateDownloader

    /// 실제 시스템 명령과 통신을 쓰는 업데이터
    public init(options: UpdateOptions) {
        self.init(options: options, runner: SystemCommandRunner())
    }

    /// 외부 명령 실행기와 통신 구성을 바꿔 만든다 (테스트용)
    init(
        options: UpdateOptions, runner: any CommandRunner,
        makeConfiguration: @escaping @Sendable () -> URLSessionConfiguration = UpdateDownloader.privateConfiguration
    ) {
        self.options = options
        self.runner = runner
        downloader = UpdateDownloader(options: options, makeConfiguration: makeConfiguration)
    }

    /// 관리자 권한 없이 번들을 바꿀 수 있는지. 새 버전을 찾은 뒤 받기 전에 확인해, 거짓이면 직접 설치를 안내한다
    /// 확인하느라 번들 옆에 만든 임시 파일은 바로 지운다
    public static func canReplace(_ bundle: URL) -> Bool {
        BundleInstaller.canReplace(bundle)
    }

    /// 안내 파일을 읽어 지금 버전보다 높은 버전이 있으면 돌려준다. 최신이면 nil
    public func check() async throws(UpdateError) -> UpdateRelease? {
        do {
            let body = try await downloader.fetchManifest()
            let release = try UpdateManifest.parse(body, platform: options.platform)
            return release.version > options.currentVersion ? release : nil
        } catch {
            throw Self.wrap(error)
        }
    }

    /// 받아서 검증하고 설치된 번들을 바꾼다. 실패하면 설치된 번들은 그대로다(`UpdateError.notRestored`만 예외)
    /// 실행 중인 앱은 계속 돌며, 다시 시작하면 새 버전이 된다
    /// 작업을 취소하면 받기는 멈추지만, 받기를 마친 뒤의 검증·교체는 끝까지 한다
    public func install(_ release: UpdateRelease) async throws(UpdateError) {
        do {
            guard Self.canReplace(options.bundle) else { throw UpdateError.notWritable(options.bundle) }
            // 받는 동안 앱이 끝나면 임시 폴더가 남는다. 설치 폴더를 어지럽히지 않게 시스템 임시 폴더에 받는다
            let scratch = try BundleInstaller.makePrivateDirectory(in: FileManager.default.temporaryDirectory)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let archive = scratch.appending(path: "update.tar.gz")
            try await downloader.fetchArchive(release, to: archive)

            let (options, runner) = (options, runner)
            try await Self.runBlocking {
                try BundleInstaller(options: options, runner: runner)
                    .install(archive: archive, expected: release.version)
            }
        } catch {
            throw Self.wrap(error)
        }
    }

    /// 오래 막는 작업을 협력 스레드 풀 밖에서 돌리고 끝나기를 기다린다
    private static func runBlocking(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }

    /// 종류를 정하지 않은 오류는 파일·명령 실행 실패다
    private static func wrap(_ error: any Error) -> UpdateError {
        error as? UpdateError ?? .io(error)
    }
}
