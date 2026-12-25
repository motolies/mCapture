import Foundation
import Testing
@testable import MCaptureCore

private let fakeSigner = UpdateSigner(
    sha1: String(repeating: "A", count: 40), sha256: String(repeating: "B", count: 64)
)!

@Suite("UpdateBundle")
struct UpdateBundleTests {
    private func installer(_ runner: any CommandRunner = SystemCommandRunner()) -> BundleInstaller {
        BundleInstaller(options: UpdateOptions(
            manifestURL: "", platform: "", currentVersion: SemanticVersion(1, 0, 0), bundle: URL(filePath: "/nonexistent"),
            signer: fakeSigner, userAgent: "", allowsHTTP: false, checkTimeout: 1, downloadTimeout: 1, maxArchiveBytes: 0
        ), runner: runner)
    }

    @Test func 폴더와_번들에_모두_쓸_수_있을_때만_바꾼다() throws {
        let folder = try UpdateTestFolder()
        let bundle = folder.url.appending(path: "Sample.app")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
        func setMode(_ url: URL, _ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        #expect(AppUpdater.canReplace(bundle))
        #expect(try folder.entries == ["Sample.app"])

        try setMode(bundle, 0o555)
        #expect(!AppUpdater.canReplace(bundle))
        #expect(try folder.entries == ["Sample.app"])
        try setMode(bundle, 0o755)

        try setMode(folder.url, 0o555)
        #expect(!AppUpdater.canReplace(bundle))
        try setMode(folder.url, 0o755)

        #expect(!AppUpdater.canReplace(folder.url.appending(path: "missing/Sample.app")))
    }

    @Test func 임시_폴더는_본인만_들어갈_수_있다() throws {
        let folder = try UpdateTestFolder()
        let made = try BundleInstaller.makePrivateDirectory(in: folder.url)
        let mode = try FileManager.default.attributesOfItem(atPath: made.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
        #expect(made.lastPathComponent.hasPrefix(".app-update-"))
        #expect(made.deletingLastPathComponent().path == folder.url.path)
    }

    @Test func 되돌리지도_못하면_옛_번들이_남은_위치를_알린다() throws {
        let folder = try UpdateTestFolder()
        func path(_ name: String) -> URL { folder.url.appending(path: name) }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: path(name).path) }
        try FileManager.default.createDirectory(at: path("Sample.app"), withIntermediateDirectories: false)
        try Data().write(to: path("Sample.app/old"))
        // 몇 번째 이름 바꾸기를 실패시킬지
        func attempt(failing: ClosedRange<Int>) -> UpdateError? {
            var calls = 0
            return #expect(throws: UpdateError.self) {
                try BundleInstaller.swap(
                    installed: path("Sample.app"), fresh: path("missing.app"), backup: path("old.app")
                ) { source, destination in
                    calls += 1
                    if failing.contains(calls) { throw POSIXError(.EACCES) }
                    try BundleInstaller.renameItem(source, destination)
                }
            }
        }
        for failing in [1...1, 2...2] {
            let error = attempt(failing: failing)
            if case .replace = error {} else { Issue.record("\(String(describing: error))") }
            #expect(exists("Sample.app/old"))
            #expect(!exists("old.app"))
        }
        let error = attempt(failing: 2...3)
        guard case let .notRestored(kept, _) = error else { Issue.record("\(String(describing: error))"); return }
        #expect(kept == path("old.app"))
        #expect(exists("old.app/old"))
        #expect(!exists("Sample.app"))
    }

    /// 실제 `codesign`: Apple이 서명한 앱은 식별자가 맞아도 고정한 인증서가 아니라서 거부한다
    @Test func 실제_codesign이_다른_사람이_서명한_앱을_거부한다() throws {
        let folder = try UpdateTestFolder()
        let app = URL(filePath: "/System/Applications/Calculator.app")
        let installer = installer()
        #expect(try installer.plistValue(app, key: "CFBundleIdentifier") == .value("com.apple.calculator"))
        let error = #expect(throws: UpdateError.self) {
            try installer.verifySignature(of: app, identifier: "com.apple.calculator", scratch: folder.url)
        }
        guard case let .signature(message) = error else { Issue.record("\(String(describing: error))"); return }
        // 1은 서명이 깨졌거나 요구사항 문법이 틀린 경우다. 3이어야 요구사항을 실제로 견준 것이다
        #expect(message.hasPrefix("종료 코드 3:"), "\(message)")
    }

    /// 불리면 실패하는 실행기
    private struct NeverRunner: CommandRunner {
        func run(_ program: String, _ arguments: [String]) throws -> CommandOutput { throw POSIXError(.EPERM) }
    }

    @Test(arguments: ["", "a\" or identifier \"b", "a b", "한글"])
    func 요구사항에_끼어들_수_있는_식별자는_명령에_넘기지_않는다(identifier: String) {
        let error = #expect(throws: UpdateError.self) {
            try installer(NeverRunner()).verifySignature(
                of: URL(filePath: "/nonexistent"), identifier: identifier, scratch: URL(filePath: "/nonexistent")
            )
        }
        if case .installed = error {} else { Issue.record("\(String(describing: error))") }
    }

    @Test func 명령의_두_출력과_종료_코드를_모두_읽는다() throws {
        // 파이프 버퍼(64 KiB)보다 많이 써도 멈추지 않는다
        let script = "cat; head -c 200000 /dev/zero | tr '\\0' e >&2; head -c 200000 /dev/zero | tr '\\0' o; exit 3"
        let output = try SystemCommandRunner().run("/bin/sh", ["-c", script])
        #expect(output.code == 3)
        #expect(output.stdout == String(repeating: "o", count: 200_000))
        #expect(output.stderr == String(repeating: "e", count: 200_000))
        #expect(try SystemCommandRunner().run("/bin/sh", ["-c", "kill -9 $$"]).failure == "종료 코드 신호: ")
        #expect(throws: (any Error).self) { try SystemCommandRunner().run("/nonexistent", []) }
    }
}

@Suite("UpdateManifest")
struct UpdateManifestTests {
    /// 올바른 안내 파일. 값이 nil이면 그 키를 뺀다
    private func body(_ changes: [String: Any?] = [:], asset: [String: Any?] = [:]) throws -> Data {
        var item: [String: Any] = [
            "url": "https://example.com/a.tar.gz", "sha256": String(repeating: "ab", count: 32), "size": 10, "future": 1,
        ]
        for (key, value) in asset { item[key] = value }
        var document: [String: Any] = [
            "schemaVersion": 1, "version": "1.2.3", "notes": "- 새 기능", "pub_date": "2026-01-01T00:00:00Z",
            "future": ["ignored": true], "platforms": ["darwin-aarch64": item],
        ]
        for (key, value) in changes { document[key] = value }
        return try JSONSerialization.data(withJSONObject: document)
    }

    @Test func 대상_플랫폼을_읽고_모르는_필드는_무시한다() throws {
        let release = try UpdateManifest.parse(body(), platform: "darwin-aarch64")
        #expect(release == UpdateRelease(
            version: SemanticVersion(1, 2, 3), notes: "- 새 기능", url: "https://example.com/a.tar.gz",
            sha256: String(repeating: "ab", count: 32), size: 10
        ))
        #expect(try UpdateManifest.parse(body(["notes": nil]), platform: "darwin-aarch64").notes == "")
    }

    @Test func 형식_번호가_다르거나_값이_없거나_틀리면_오류다() throws {
        var broken: [(Data, String)] = []
        let documents: [[String: Any?]] = [
            ["schemaVersion": 2], ["schemaVersion": nil], ["version": nil], ["version": "1.2"],
            ["version": "1.2.3-rc.1"], ["version": "1.2.3+1"], ["platforms": [String: Any]()], ["platforms": nil],
        ]
        for change in documents { broken.append((try body(change), "darwin-aarch64")) }
        let assets: [[String: Any?]] = [
            ["url": nil], ["sha256": nil], ["sha256": "xyz"], ["sha256": String(repeating: "g", count: 64)],
            ["size": nil], ["size": -1],
        ]
        for change in assets { broken.append((try body(asset: change), "darwin-aarch64")) }
        broken.append((Data("not json".utf8), "darwin-aarch64"))
        broken.append((try body(), "darwin-x86_64"))

        for (data, platform) in broken {
            let error = #expect(throws: UpdateError.self) { try UpdateManifest.parse(data, platform: platform) }
            if case .manifest = error {} else { Issue.record("\(String(decoding: data, as: UTF8.self))") }
        }
    }

    @Test func 버전은_문자열이_아니라_숫자로_비교한다() throws {
        let current = SemanticVersion(0, 9, 0)
        for (found, newer) in [("0.10.0", true), ("0.9.1", true), ("1.0.0", true), ("0.9.0", false), ("0.8.9", false)] {
            #expect((try #require(SemanticVersion(found)) > current) == newer, "\(found)")
        }
        #expect(SemanticVersion("0.10.0")?.description == "0.10.0")
    }

    @Test(arguments: [
        "", "1", "1.2", "1.2.3.4", "01.2.3", "1.02.3", "1.2.03", "1.2.3-rc.1", "1.2.3+1", "v1.2.3", " 1.2.3", "1.2.3\n",
        "1..3", "+1.2.3", "-1.2.3", "１.2.3", "99999999999999999999.0.0",
    ])
    func 엄격한_세_자리_버전만_읽는다(text: String) {
        #expect(SemanticVersion(text) == nil)
    }
}

@Suite("UpdateStatus")
struct UpdateStatusTests {
    private func ready(_ version: String) -> UpdateStatus { .ready(version: version, notes: "") }

    @Test func 공식_빌드의_production과_명시한_리허설만_켜진다() {
        let url = "http://127.0.0.1/latest.json"
        #expect(UpdateSource.select(isOfficialBuild: true, variant: .dev) { url } == .rehearsal(url))
        #expect(UpdateSource.select(isOfficialBuild: true, variant: .dev) { nil } == .disabled)
        #expect(UpdateSource.select(isOfficialBuild: true, variant: .dev) { "" } == .disabled)
        #expect(UpdateSource.select(isOfficialBuild: false, variant: .dev) { url } == .disabled)
    }

    @Test func production은_리허설_주소를_읽지도_않는다() {
        for (official, expected) in [(true, UpdateSource.release), (false, .disabled)] {
            let source = UpdateSource.select(isOfficialBuild: official, variant: .production) {
                Issue.record("production이 리허설 주소를 읽었다")
                return "http://127.0.0.1/latest.json"
            }
            #expect(source == expected)
        }
    }

    @Test func 번들_밖에서_실행하거나_지문이_없으면_끈다() {
        let inside = UpdateActivation.appBundle(containing: URL(filePath: "/X/Foo.app/Contents/MacOS/foo"))
        #expect(inside?.path == "/X/Foo.app")
        let on = UpdateActivation(source: .release, bundle: inside)
        #expect(on.isEnabled)
        #expect(on.initialStatus == .idle)

        for path in ["/r/.build/release/foo", "/X/Foo/Contents/MacOS/foo", "/X/Foo.app/Contents/Helpers/foo", "/foo", "/"] {
            let bundle = UpdateActivation.appBundle(containing: URL(filePath: path))
            #expect(bundle == nil, "\(path)")
            let off = UpdateActivation(source: .release, bundle: bundle)
            #expect(!off.isEnabled)
            #expect(off.initialStatus == .disabled)
        }
        #expect(UpdateActivation(source: .disabled, bundle: inside).initialStatus == .disabled)
        #expect(UpdateActivation(source: .release, bundle: inside, signer: nil).initialStatus == .disabled)
    }

    @Test func http는_리허설에서만_허용한다() {
        func options(_ source: UpdateSource) -> UpdateOptions? {
            UpdateActivation(source: source, bundle: URL(filePath: "/X/Foo.app")).options(
                releaseManifestURL: "https://example.com/latest.json", platform: "p",
                currentVersion: SemanticVersion(1, 0, 0), userAgent: "u", checkTimeout: 1, downloadTimeout: 2,
                maxArchiveBytes: 3
            )
        }
        #expect(options(.disabled) == nil)
        #expect(options(.release)?.manifestURL == "https://example.com/latest.json")
        #expect(options(.release)?.allowsHTTP == false)
        #expect(options(.release)?.signer == UpdateSigner.pinned)
        #expect(options(.rehearsal("http://127.0.0.1/a"))?.manifestURL == "http://127.0.0.1/a")
        #expect(options(.rehearsal("http://127.0.0.1/a"))?.allowsHTTP == true)
    }

    @Test func 보이는_안내는_새_확인의_진행이나_실패로_지워지지_않는다() {
        let failed = UpdateStatus.failed(message: "x")
        for next in [.checking, .downloading(version: "2.0.0"), failed, .idle, .blocked(version: "2.0.0")] {
            #expect(ready("1.1.0").advance(next) == ready("1.1.0"))
            #expect(UpdateStatus.idle.advance(next) == next)
        }
        #expect(ready("1.1.0").advance(ready("1.2.0")) == ready("1.2.0"))

        let blocked = UpdateStatus.blocked(version: "1.1.0")
        for next in [.checking, .downloading(version: "1.1.0"), failed] {
            #expect(blocked.advance(next) == blocked)
        }
        // 폴더에 쓸 수 있게 됐거나, 더 새 버전이 나왔거나, 그 버전이 내려갔으면 바뀐다
        for next in [ready("1.1.0"), .blocked(version: "1.2.0"), .idle] {
            #expect(blocked.advance(next) == next)
        }

        #expect(ready("1.1.0").isShown && blocked.isShown)
        for hidden in [UpdateStatus.disabled, .idle, .checking, .downloading(version: "1.1.0"), failed] {
            #expect(!hidden.isShown)
        }
    }

    @Test func 바꿔_둔_버전보다_새것일_때만_다시_받는다() throws {
        for (found, expected) in [("0.9.0", false), ("0.8.0", false), ("0.10.0", true), ("0.9.1", true)] {
            #expect(ready("0.9.0").needsInstall(try #require(SemanticVersion(found))) == expected, "\(found)")
        }
        for status in [UpdateStatus.checking, .blocked(version: "0.9.0"), .failed(message: "x")] {
            #expect(status.needsInstall(SemanticVersion(0, 9, 0)))
        }
    }

    @Test func 공식_빌드_표시는_불리언_true만_인정한다() throws {
        func isOfficial(_ value: Any) -> Bool { UpdateSource.isOfficialBuild(infoDictionary: ["MCaptureUpdater": value]) }
        #expect(isOfficial(true))
        for value in [false, "true", "1", 1, 1.0] as [Any] { #expect(!isOfficial(value), "\(value)") }
        #expect(!UpdateSource.isOfficialBuild(infoDictionary: nil))
        #expect(!UpdateSource.isOfficialBuild(infoDictionary: [:]))

        // Info.plist에서 읽은 값도 같다
        for (xml, expected) in [("<true/>", true), ("<false/>", false), ("<integer>1</integer>", false), ("<string>true</string>", false)] {
            let plist = Data("<plist version=\"1.0\"><dict><key>MCaptureUpdater</key>\(xml)</dict></plist>".utf8)
            let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
            #expect(UpdateSource.isOfficialBuild(infoDictionary: info) == expected, "\(xml)")
        }
    }

    @Test func 고정_지문은_저장소의_서명_정보와_같다() throws {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let json = try Data(contentsOf: root.appending(path: "packaging/signing-identity.json"))
        let pinned = try #require(UpdateSigner.pinned)
        #expect(UpdateSigner(identityJSON: json) == pinned)
    }

    @Test func 형식이_틀린_서명_정보는_읽지_않는다() {
        func pin(_ schema: Int, _ sha1: Int, _ sha256: Int, _ letter: String = "A") -> String {
            let (first, second) = (String(repeating: letter, count: sha1), String(repeating: "B", count: sha256))
            return #"{"schemaVersion":\#(schema),"commonName":"x","sha1":"\#(first)","sha256":"\#(second)"}"#
        }
        #expect(UpdateSigner(identityJSON: Data(pin(1, 40, 64).utf8)) == fakeSigner)
        #expect(UpdateSigner(identityJSON: Data(pin(1, 40, 64, "a").utf8)) == fakeSigner)
        for broken in [
            pin(2, 40, 64), pin(1, 39, 64), pin(1, 40, 40), pin(1, 40, 64, "G"), #"{"schemaVersion":1}"#, "not json",
        ] {
            #expect(UpdateSigner(identityJSON: Data(broken.utf8)) == nil, "\(broken)")
        }
    }
}
