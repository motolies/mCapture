import AppKit
import Combine
import MCaptureCore

/// 업데이터가 하는 일 세 가지. 실제로는 `AppUpdater`를 부르고 테스트에서는 가짜로 바꾼다
struct UpdateClient: Sendable {
    /// 새 버전이 있으면 돌려준다. 최신이면 nil
    var check: @Sendable () async throws(UpdateError) -> UpdateRelease?
    /// 관리자 권한 없이 설치된 번들을 바꿀 수 있는지
    var canReplace: @Sendable () -> Bool
    /// 받아서 검증하고 설치된 번들을 바꾼다
    var install: @Sendable (UpdateRelease) async throws(UpdateError) -> Void
}

extension UpdateClient {
    /// 실제 통신과 번들 교체
    init(options: UpdateOptions) {
        let updater = AppUpdater(options: options)
        self.init(
            check: { () async throws(UpdateError) in try await updater.check() },
            canReplace: { AppUpdater.canReplace(options.bundle) },
            install: { (release) async throws(UpdateError) in try await updater.install(release) }
        )
    }
}

/// 수동 확인의 결과 알림
struct UpdateNotice: Equatable {
    let message: String
    /// 사용자가 읽고 움직여야 하는 안내. 주황 경고 아이콘으로 오래 보인다
    let isWarning: Bool
}

/// 인앱 업데이트의 확인·설치 흐름과 상태. 앱에 하나만 두고 메뉴바와 설정 화면이 함께 지켜본다
///
/// 새 버전은 받아서 바꿔 두기만 하고, 실행 중인 앱은 그대로 둔다. 다시 시작하는 시점은 사용자가 고른다
@MainActor
final class UpdateController: ObservableObject {
    /// 최신 릴리스의 안내 파일. `scripts/release.mjs`가 만들고 게시한다
    private static let releaseManifestURL = "https://github.com/motolies/mCapture/releases/latest/download/latest.json"
    /// 직접 설치할 때 여는 릴리스 페이지
    private static let releasePage = URL(string: "https://github.com/motolies/mCapture/releases/latest")!
    /// 안내 파일에서 이 빌드가 읽을 항목
    private static let platform = "darwin-aarch64"
    private static let userAgent = "mCapture"
    /// 앱을 켠 뒤 첫 자동 확인까지의 시간
    private static let firstCheckDelay = Duration.seconds(20)
    /// 자동 확인 간격
    private static let checkInterval = Duration.seconds(6 * 60 * 60)
    /// 안내 파일 요청의 시간 제한(초)
    private static let checkTimeout: TimeInterval = 2 * 60
    /// 묶음 요청의 시간 제한(초)
    private static let downloadTimeout: TimeInterval = 15 * 60
    /// 묶음의 크기 상한
    private static let maxArchiveBytes: UInt64 = 300 * 1024 * 1024

    /// 화면에 보일 상태. `advance(_:)`로만 옮긴다
    @Published private(set) var status: UpdateStatus
    /// 확인·설치가 도는 중인지. 이미 보이는 안내(`ready` 등)는 확인 중에도 그대로라 상태만으로는 알 수 없다
    @Published private(set) var isBusy = false
    /// 이번 실행에서 안내 파일을 읽는 데 성공한 적이 있는지. `idle`이 최신인지 확인 전인지 가른다
    @Published private(set) var hasChecked = false
    /// 다시 시작 요청 (AppDelegate가 종료 뒤 다시 열기로 처리한다)
    var onRestart: (@MainActor () -> Void)?

    /// nil이면 업데이터가 꺼져 있다
    private let client: UpdateClient?
    private let currentVersion: String
    private let preferences: Preferences
    private let announce: @MainActor (UpdateNotice) -> Void
    private var autoCheck: Task<Void, Never>?
    /// 지금 도는 확인·설치
    private var running: Task<UpdateStatus, Never>?
    /// `running`이 끝나면 이어서 돌 한 번. 기다리는 동안 온 요청은 모두 이것을 함께 쓴다
    private var queued: Task<UpdateStatus, Never>?

    /// 이 실행의 빌드 표시·번들 ID·실행 위치로 업데이터를 켤지 정한다
    convenience init(preferences: Preferences) {
        let source = UpdateSource.select(
            isOfficialBuild: UpdateSource.isOfficialBuild(infoDictionary: Bundle.main.infoDictionary),
            variant: .current,
            // 환경 변수는 이 클로저 안에서만 읽는다. production에서는 불리지 않아 주소를 바꿔치기할 수 없다
            rehearsalURL: { ProcessInfo.processInfo.environment["MCAPTURE_UPDATER_ENDPOINT"] }
        )
        let activation = UpdateActivation(
            source: source, bundle: Bundle.main.executableURL.flatMap(UpdateActivation.appBundle(containing:))
        )
        let version = AppVersion.current.version ?? ""
        // 지금 버전을 읽지 못하면 새 버전인지 판단할 수 없으므로 끈다
        let options = SemanticVersion(version).flatMap {
            activation.options(
                releaseManifestURL: Self.releaseManifestURL, platform: Self.platform, currentVersion: $0,
                userAgent: Self.userAgent, checkTimeout: Self.checkTimeout, downloadTimeout: Self.downloadTimeout,
                maxArchiveBytes: Self.maxArchiveBytes
            )
        }
        self.init(client: options.map(UpdateClient.init(options:)), currentVersion: version, preferences: preferences)
    }

    /// 업데이터와 알림을 바꿔 만든다 (테스트용). `client`가 nil이면 꺼진 컨트롤러다
    init(
        client: UpdateClient?, currentVersion: String, preferences: Preferences,
        announce: @escaping @MainActor (UpdateNotice) -> Void = UpdateController.showToast
    ) {
        self.client = client
        self.currentVersion = currentVersion
        self.preferences = preferences
        self.announce = announce
        status = client == nil ? .disabled : .idle
    }

    /// 이 실행이 스스로 업데이트하는지
    var isEnabled: Bool { client != nil }

    // MARK: - 확인

    /// 자동 확인 루프를 띄운다. 꺼져 있으면 아무것도 하지 않는다
    func start() {
        guard isEnabled, autoCheck == nil else { return }
        Log.update.notice("업데이터 켜짐: 지금 \(self.currentVersion, privacy: .public)")
        autoCheck = Task { [weak self] in
            var delay = Self.firstCheckDelay
            while true {
                do { try await Task.sleep(for: delay) } catch { return }
                guard self != nil else { return }
                await self?.runAutoCheck()
                delay = Self.checkInterval
            }
        }
    }

    /// 자동 확인 한 주기. 설정을 매번 읽으므로 끄고 켜는 데 다시 시작할 필요가 없다. 결과는 알리지 않고 기록만 남긴다
    func runAutoCheck() async {
        guard isEnabled, preferences.updateAutoCheck else { return }
        _ = await checkAndInstall().value
    }

    /// 사용자가 누른 확인. 끝나면 결과를 알린다
    func checkNow() {
        guard isEnabled else { return }
        Task { await runManualCheck() }
    }

    /// 수동 확인 한 번과 결과 알림
    func runManualCheck() async {
        guard isEnabled else { return }
        let result = await checkAndInstall().value
        if let notice = Self.notice(for: result, currentVersion: currentVersion) { announce(notice) }
    }

    /// 확인·설치를 한 번 한다. 이미 돌고 있으면 겹쳐 돌리지 않고 끝난 뒤에 이어서 한 번 한다
    private func checkAndInstall() -> Task<UpdateStatus, Never> {
        if let queued { return queued }
        let previous = running
        let task = Task {
            if let previous {
                _ = await previous.value
                running = queued
                queued = nil
            }
            isBusy = true
            let result = await run()
            running = nil
            isBusy = queued != nil
            return result
        }
        if previous == nil { running = task } else { queued = task }
        return task
    }

    /// 확인하고, 새 버전이면 받아서 번들을 바꾼다. 이번 확인의 결과를 돌려준다
    /// 이미 보이는 안내는 실패로 지워지지 않으므로, 결과가 `status`와 다를 수 있다
    private func run() async -> UpdateStatus {
        guard let client else { return .disabled }
        advance(.checking)
        let result = await perform(client)
        advance(result)
        // 새로 찾은 것이 없어도 바꿔 둔 버전이 기다리고 있으면 "최신"이 아니라 그 안내가 결과다
        return result == .idle ? status : result
    }

    /// 확인 → 쓸 수 있는지 확인 → 받아서 설치. 다음 상태를 돌려준다
    private func perform(_ client: UpdateClient) async -> UpdateStatus {
        Log.update.notice("확인 시작")
        let found: UpdateRelease?
        do {
            found = try await client.check()
        } catch {
            Log.update.error("확인 실패: \(Self.logText(error), privacy: .public)")
            return .failed(message: Self.checkFailure)
        }
        hasChecked = true
        guard let release = found else {
            Log.update.notice("확인 결과: 최신")
            return .idle
        }
        let version = release.version.description
        guard status.needsInstall(release.version) else {
            Log.update.notice("확인 결과: \(version, privacy: .public)은 이미 받아 둔 버전보다 새것이 아님")
            return status
        }
        // 쓸 수 없는 폴더면 받기 전에 알린다
        guard client.canReplace() else {
            Log.update.notice("확인 결과: \(version, privacy: .public), 설치 폴더에 쓸 수 없어 받지 않음")
            return .blocked(version: version)
        }
        Log.update.notice("받기·설치 시작: \(version, privacy: .public)")
        advance(.downloading(version: version))
        do {
            try await client.install(release)
        } catch {
            Log.update.error("설치 실패: \(version, privacy: .public), \(Self.logText(error), privacy: .public)")
            return .failed(message: Self.installFailure(version: version, error: error))
        }
        Log.update.notice("설치 완료: \(version, privacy: .public), 다시 시작하면 적용")
        return .ready(version: version, notes: release.notes)
    }

    /// 상태를 옮긴다. 그대로면 화면에 알리지 않는다
    private func advance(_ next: UpdateStatus) {
        let moved = status.advance(next)
        if moved != status { status = moved }
    }

    // MARK: - 사용자 동작

    /// 바꿔 둔 새 버전으로 다시 시작한다. 바꿔 둔 것이 없으면 아무것도 하지 않는다
    /// `Task` 안에서 부르지 않는다. 종료 대기가 메인 큐를 막아 저장을 끝내지 못한다 (메뉴·단추에서 바로 부른다)
    func restart() {
        guard case let .ready(version, _) = status else { return }
        Log.update.notice("다시 시작 요청: \(version, privacy: .public)")
        onRestart?()
    }

    /// 직접 설치할 릴리스 페이지를 기본 브라우저로 연다
    func openReleasePage() {
        NSWorkspace.shared.open(Self.releasePage)
    }

    // MARK: - 문구

    private static let checkFailure = "새 버전 정보를 읽지 못했습니다. 인터넷 연결을 확인하고 다시 시도하세요."

    /// 설치 실패 안내. 옛 앱을 제자리로 되돌리지 못한 드문 경우에는 옮겨 둔 위치를 알린다
    private static func installFailure(version: String, error: UpdateError) -> String {
        if case let .notRestored(kept, _) = error {
            return "\(version) 설치가 중간에 멈춰 쓰던 앱을 \(kept.path)에 옮겨 두었습니다. 새 버전을 직접 설치하세요."
        }
        return "\(version)을 받거나 설치하지 못했습니다. 잠시 뒤 다시 시도하세요."
    }

    /// 기록에 남길 이유. 주소에는 임시 접근 서명이 들어 있을 수 있어 싣지 않는다
    static func logText(_ error: UpdateError) -> String {
        if case .insecureURL = error { return "허용하지 않는 주소입니다" }
        return error.description
    }

    /// 수동 확인의 결과 알림. 진행 중이거나 꺼진 상태는 알리지 않는다
    static func notice(for result: UpdateStatus, currentVersion: String) -> UpdateNotice? {
        switch result {
        case .disabled, .checking, .downloading:
            nil
        case .idle:
            UpdateNotice(message: "최신 버전입니다 (\(currentVersion))", isWarning: false)
        case let .ready(version, _):
            UpdateNotice(message: "\(version)을 받았습니다 — 메뉴바 아이콘 › 다시 시작하여 적용", isWarning: false)
        case let .blocked(version):
            UpdateNotice(message: "새 버전 \(version) — 설치 폴더에 쓸 수 없어 직접 설치해야 합니다", isWarning: true)
        case let .failed(message):
            UpdateNotice(message: message, isWarning: true)
        }
    }

    /// 설정 화면의 상태 한 줄
    static func summary(of status: UpdateStatus, hasChecked: Bool) -> String {
        switch status {
        case .disabled: "꺼짐"
        case .idle: hasChecked ? "최신 버전입니다" : "확인 전"
        case .checking: "확인 중…"
        case let .downloading(version): "\(version) 받는 중…"
        case let .ready(version, _): "다시 시작하면 \(version) 적용"
        case let .blocked(version): "\(version) — 직접 설치 필요"
        case let .failed(message): message
        }
    }

    /// 알림을 토스트로 띄운다
    private static func showToast(_ notice: UpdateNotice) {
        if notice.isWarning {
            ToastPanel.show(notice.message, systemImage: "exclamationmark.triangle.fill", tint: .orange, duration: .seconds(5))
        } else {
            ToastPanel.show(notice.message, duration: .seconds(3))
        }
    }
}
