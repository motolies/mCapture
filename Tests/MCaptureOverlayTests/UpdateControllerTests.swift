import AppKit
import Foundation
import Testing
@testable import mCapture
@testable import MCaptureCore

/// 정한 대로 답하고 불린 횟수와 동시 진입 수를 세는 가짜 업데이터. 통신과 파일 변경을 하지 않는다
@MainActor
private final class FakeUpdater {
    var found: Result<String?, UpdateError> = .success(nil)
    var writable = true
    var installError: UpdateError?
    private(set) var checks = 0
    private(set) var installs: [String] = []
    private(set) var maxActive = 0
    private var active = 0
    /// 확인·설치 중에 불린다. 진행 중 상태를 보거나 그 사이에 다른 요청을 넣는다
    var onCheck: () -> Void = {}
    var onInstall: () -> Void = {}

    var client: UpdateClient {
        // canReplace는 컨트롤러가 메인에서 부른다
        UpdateClient(
            check: { () async throws(UpdateError) in try await self.check() },
            canReplace: { MainActor.assumeIsolated { self.writable } },
            install: { (release) async throws(UpdateError) in try await self.install(release) }
        )
    }

    private func check() async throws(UpdateError) -> UpdateRelease? {
        checks += 1
        await enter(onCheck)
        guard let version = try found.get() else { return nil }
        return UpdateRelease(version: SemanticVersion(version)!, notes: "변경 \(version)", url: "", sha256: "", size: 0)
    }

    private func install(_ release: UpdateRelease) async throws(UpdateError) {
        installs.append(release.version.description)
        await enter(onInstall)
        if let installError { throw installError }
    }

    // 다른 요청이 끼어들 틈을 주면서 동시에 들어온 수를 센다
    private func enter(_ body: () -> Void) async {
        active += 1
        maxActive = max(maxActive, active)
        body()
        for _ in 0..<20 { await Task.yield() }
        active -= 1
    }
}

/// 알림을 화면에 띄우지 않고 모은다
@MainActor
private final class Notices {
    var all: [UpdateNotice] = []
}

@Suite @MainActor
struct UpdateControllerTests {
    private static let checkFailure = "새 버전 정보를 읽지 못했습니다. 인터넷 연결을 확인하고 다시 시도하세요."

    /// 시험마다 따로 쓰는 설정 도메인으로 컨트롤러를 만들어 넘긴다
    private func withController(
        _ fake: FakeUpdater?, autoCheck: Bool = true,
        _ body: (UpdateController, Notices) async throws -> Void
    ) async throws {
        let name = "mCapture-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(autoCheck, forKey: Preferences.Key.updateAutoCheck)
        let notices = Notices()
        let controller = UpdateController(
            client: fake?.client, currentVersion: "0.6.14", preferences: Preferences(defaults: defaults),
            announce: { notices.all.append($0) }
        )
        try await body(controller, notices)
    }

    @Test func latestVersionStaysIdle() async throws {
        let fake = FakeUpdater()
        try await withController(fake) { controller, notices in
            #expect(controller.status == .idle)
            #expect(!controller.hasChecked)
            fake.onCheck = {
                #expect(controller.status == .checking)
                #expect(controller.isBusy)
            }
            await controller.runManualCheck()
            #expect(controller.status == .idle)
            #expect(controller.hasChecked)
            #expect(!controller.isBusy)
            #expect(fake.installs.isEmpty)
            #expect(notices.all == [UpdateNotice(message: "최신 버전입니다 (0.6.14)", isWarning: false)])
        }
    }

    @Test func newVersionIsDownloadedThenReady() async throws {
        let fake = FakeUpdater()
        fake.found = .success("0.6.15")
        try await withController(fake) { controller, notices in
            fake.onInstall = { #expect(controller.status == .downloading(version: "0.6.15")) }
            await controller.runManualCheck()
            #expect(controller.status == .ready(version: "0.6.15", notes: "변경 0.6.15"))
            #expect(fake.installs == ["0.6.15"])
            #expect(notices.all == [
                UpdateNotice(message: "0.6.15을 받았습니다 — 메뉴바 아이콘 › 다시 시작하여 적용", isWarning: false),
            ])
        }
    }

    @Test func unwritableFolderBlocksWithoutDownloading() async throws {
        let fake = FakeUpdater()
        fake.found = .success("0.6.15")
        fake.writable = false
        try await withController(fake) { controller, notices in
            await controller.runManualCheck()
            #expect(controller.status == .blocked(version: "0.6.15"))
            #expect(fake.installs.isEmpty)
            #expect(notices.all == [
                UpdateNotice(message: "새 버전 0.6.15 — 설치 폴더에 쓸 수 없어 직접 설치해야 합니다", isWarning: true),
            ])
        }
    }

    @Test func checkFailureShowsItsMessage() async throws {
        let fake = FakeUpdater()
        fake.found = .failure(.status(500))
        try await withController(fake) { controller, notices in
            await controller.runManualCheck()
            #expect(controller.status == .failed(message: Self.checkFailure))
            #expect(!controller.hasChecked)
            #expect(notices.all == [UpdateNotice(message: Self.checkFailure, isWarning: true)])
        }
    }

    @Test func installFailureShowsItsMessage() async throws {
        let fake = FakeUpdater()
        fake.found = .success("0.6.15")
        fake.installError = .hashMismatch
        try await withController(fake) { controller, _ in
            await controller.runAutoCheck()
            #expect(controller.status == .failed(message: "0.6.15을 받거나 설치하지 못했습니다. 잠시 뒤 다시 시도하세요."))
        }
    }

    @Test func unrestoredBundleTellsWhereItIsKept() async throws {
        let fake = FakeUpdater()
        fake.found = .success("0.6.15")
        fake.installError = .notRestored(kept: URL(filePath: "/Applications/.app-update-x/old.app"), source: CancellationError())
        try await withController(fake) { controller, _ in
            await controller.runAutoCheck()
            let message = "0.6.15 설치가 중간에 멈춰 쓰던 앱을 /Applications/.app-update-x/old.app에 옮겨 두었습니다. 새 버전을 직접 설치하세요."
            #expect(controller.status == .failed(message: message))
        }
    }

    @Test func onlyNewerThanReadyIsDownloadedAgain() async throws {
        let fake = FakeUpdater()
        fake.found = .success("0.6.16")
        try await withController(fake) { controller, notices in
            await controller.runAutoCheck()
            for version in ["0.6.16", "0.6.15"] {
                fake.found = .success(version)
                await controller.runAutoCheck()
            }
            #expect(fake.installs == ["0.6.16"])
            #expect(controller.status == .ready(version: "0.6.16", notes: "변경 0.6.16"))

            // 새로 찾은 것이 없어도 바꿔 둔 버전이 있으면 "최신"이라고 알리지 않는다
            fake.found = .success(nil)
            await controller.runManualCheck()
            #expect(notices.all.map(\.message) == ["0.6.16을 받았습니다 — 메뉴바 아이콘 › 다시 시작하여 적용"])

            fake.found = .success("0.6.17")
            await controller.runAutoCheck()
            #expect(fake.installs == ["0.6.16", "0.6.17"])
            #expect(controller.status == .ready(version: "0.6.17", notes: "변경 0.6.17"))
        }
    }

    @Test(arguments: [true, false]) func shownStatusSurvivesLaterFailure(writable: Bool) async throws {
        let fake = FakeUpdater()
        fake.found = .success("0.6.15")
        fake.writable = writable
        try await withController(fake) { controller, notices in
            await controller.runAutoCheck()
            let shown = controller.status
            #expect(shown.isShown)
            fake.found = .failure(.network("끊김"))
            await controller.runManualCheck()
            #expect(controller.status == shown)
            // 안내는 남지만 누른 사람에게는 이번 확인의 실패를 알린다
            #expect(notices.all == [UpdateNotice(message: Self.checkFailure, isWarning: true)])
        }
    }

    @Test func overlappingRequestsRunOneAtATime() async throws {
        let fake = FakeUpdater()
        try await withController(fake) { controller, _ in
            var extra: [Task<Void, Never>] = []
            fake.onCheck = {
                // 첫 확인이 도는 동안 세 번 더 요청한다
                guard fake.checks == 1 else { return }
                extra = [
                    Task { await controller.runManualCheck() },
                    Task { await controller.runAutoCheck() },
                    Task { await controller.runManualCheck() },
                ]
            }
            await controller.runAutoCheck()
            #expect(extra.count == 3)
            for task in extra { await task.value }
            #expect(fake.maxActive == 1)
            #expect(fake.checks == 2)
            #expect(!controller.isBusy)

            await controller.runAutoCheck()
            #expect(fake.checks == 3)
        }
    }

    @Test func autoCheckFollowsTheSettingAndStaysQuiet() async throws {
        let fake = FakeUpdater()
        fake.found = .failure(.status(404))
        try await withController(fake, autoCheck: false) { controller, notices in
            await controller.runAutoCheck()
            #expect(fake.checks == 0)
            // 자동 확인을 꺼도 직접 누른 확인은 한다
            await controller.runManualCheck()
            #expect(fake.checks == 1)
            #expect(notices.all.count == 1)
        }
        try await withController(fake) { controller, notices in
            await controller.runAutoCheck()
            #expect(fake.checks == 2)
            #expect(notices.all.isEmpty)
        }
    }

    @Test func autoCheckIsOnByDefault() throws {
        let name = "mCapture-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(Preferences(defaults: defaults).updateAutoCheck)
    }

    @Test func disabledControllerDoesNothing() async throws {
        try await withController(nil) { controller, notices in
            var restarts = 0
            controller.onRestart = { restarts += 1 }
            controller.start()
            await controller.runAutoCheck()
            await controller.runManualCheck()
            controller.restart()
            #expect(!controller.isEnabled)
            #expect(controller.status == .disabled)
            #expect(notices.all.isEmpty)
            #expect(restarts == 0)
        }
    }

    @Test func restartsOnlyWhenReady() async throws {
        let fake = FakeUpdater()
        try await withController(fake) { controller, _ in
            var restarts = 0
            controller.onRestart = { restarts += 1 }
            controller.restart()
            #expect(restarts == 0)
            fake.found = .success("0.6.15")
            await controller.runAutoCheck()
            controller.restart()
            #expect(restarts == 1)
        }
    }

    @Test func summaryTellsUncheckedFromLatest() {
        #expect(UpdateController.summary(of: .idle, hasChecked: false) == "확인 전")
        #expect(UpdateController.summary(of: .idle, hasChecked: true) == "최신 버전입니다")
        #expect(UpdateController.summary(of: .downloading(version: "0.6.15"), hasChecked: true) == "0.6.15 받는 중…")
        #expect(UpdateController.summary(of: .ready(version: "0.6.15", notes: ""), hasChecked: true) == "다시 시작하면 0.6.15 적용")
        #expect(UpdateController.summary(of: .blocked(version: "0.6.15"), hasChecked: true) == "0.6.15 — 직접 설치 필요")
        #expect(UpdateController.summary(of: .failed(message: "실패"), hasChecked: true) == "실패")
    }

    @Test func logOmitsAddresses() {
        #expect(!UpdateController.logText(.insecureURL("http://example.com/?token=secret")).contains("example.com"))
    }

    @Test(arguments: [true, false]) func badgeKeepsSizeAndTemplate(template: Bool) {
        let icon = NSImage(size: NSSize(width: 18, height: 16), flipped: false) { _ in true }
        icon.isTemplate = template
        let badged = StatusItemController.badged(icon, color: .black)
        #expect(badged.isTemplate == template)
        #expect(badged.size == icon.size)
    }
}

/// 다시 열기 도우미의 인자 조립. 도우미를 띄우지 않는다
@Suite struct AppRelauncherTests {
    @Test func valuesArePositionalArguments() {
        let path = "/tmp/it's \"my\" $(app)/m Capture.app"
        let arguments = AppRelauncher.shellArguments(
            pid: 4242, bundle: URL(filePath: path), arguments: ["-findFileEnabled", "NO", "a b'c"]
        )
        #expect(arguments == ["-c", AppRelauncher.script, "sh", "4242", path, "-findFileEnabled", "NO", "a b'c"])
        #expect(!AppRelauncher.script.contains("4242"))
        #expect(!AppRelauncher.script.contains("Capture"))
    }

    @Test func noExtraArgumentsWhenLaunchedPlain() {
        let arguments = AppRelauncher.shellArguments(pid: 1, bundle: URL(filePath: "/Applications/mCapture.app"), arguments: [])
        #expect(Array(arguments.dropFirst(2)) == ["sh", "1", "/Applications/mCapture.app"])
    }
}
