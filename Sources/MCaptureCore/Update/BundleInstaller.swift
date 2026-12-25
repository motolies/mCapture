import CryptoKit
import Foundation

/// 받은 묶음을 풀어 검증하고 설치된 번들과 바꾼다. 검증을 모두 통과하기 전에는 설치된 번들을 건드리지 않는다
/// 모든 함수가 호출한 스레드를 막으므로 협력 스레드 풀 밖에서 부른다
struct BundleInstaller {
    private static let tar = "/usr/bin/tar"
    private static let codesign = "/usr/bin/codesign"
    private static let plutil = "/usr/bin/plutil"
    private static let touch = "/usr/bin/touch"

    /// 임시 파일·폴더 이름의 앞부분. 점으로 시작해 Finder에 보이지 않는다
    static let temporaryPrefix = ".app-update-"

    let options: UpdateOptions
    let runner: any CommandRunner

    /// 관리자 권한 없이 번들을 바꿀 수 있는지. 번들이 놓인 폴더에 임시 파일을 만들어 보고, 번들도 같은 사용자의
    /// 것이며 쓸 수 있는지 본다 (남의 폴더는 부모에 쓸 수 있어도 옮길 수 없다)
    static func canReplace(_ bundle: URL) -> Bool {
        var template = temporaryTemplate(in: bundle.deletingLastPathComponent())
        let probe = mkstemp(&template)
        guard probe >= 0 else { return false }
        defer {
            unlink(template)
            close(probe)
        }
        var probeInfo = stat()
        var bundleInfo = stat()
        guard fstat(probe, &probeInfo) == 0, stat(bundle.path, &bundleInfo) == 0 else { return false }
        return probeInfo.st_uid == bundleInfo.st_uid && bundleInfo.st_mode & 0o200 != 0
    }

    /// 본인만 들어갈 수 있는(0700) 임시 폴더를 만든다. 지우는 것은 부른 쪽의 책임이다
    static func makePrivateDirectory(in parent: URL) throws -> URL {
        var template = temporaryTemplate(in: parent)
        guard mkdtemp(&template) != nil else { throw posixError() }
        let path = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return URL(filePath: path, directoryHint: .isDirectory)
    }

    /// 묶음을 설치된 번들과 같은 폴더의 임시 폴더에 풀어 검증하고 바꾼다. 같은 볼륨이라 이름만 바꿔 옮길 수 있다
    func install(archive: URL, expected: SemanticVersion) throws {
        let installed = options.bundle
        let name = installed.lastPathComponent
        let work = try Self.makePrivateDirectory(in: installed.deletingLastPathComponent())
        var keepsWork = false
        defer {
            if !keepsWork { try? FileManager.default.removeItem(at: work) }
        }
        let unpacked = work.appending(path: "new", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: false)
        try unpack(archive, into: unpacked, name: name)

        let fresh = unpacked.appending(path: name, directoryHint: .isDirectory)
        let identifier: String
        switch try plistValue(installed, key: "CFBundleIdentifier") {
        case let .value(value): identifier = value
        case let .unreadable(reason): throw UpdateError.installed(reason)
        }
        try verifySignature(of: fresh, identifier: identifier, scratch: work)
        try verifyVersion(of: fresh, expected: expected)

        do {
            try Self.swap(installed: installed, fresh: fresh, backup: work.appending(path: "old.app"))
        } catch {
            // 옛 번들이 이 폴더에만 있으면 지우지 않는다
            if case UpdateError.notRestored = error { keepsWork = true }
            throw error
        }
        // Finder·Dock이 새 정보를 읽게 한다. 이미 바꿨으므로 실패해도 설치는 성공이다
        _ = try? runner.run(Self.touch, [installed.path])
    }

    /// 묶음을 풀고 최상위에 `name` 폴더 하나만 있는지 본다. 링크는 풀린 폴더 밖을 가리킬 수 있어 받지 않는다
    private func unpack(_ archive: URL, into destination: URL, name: String) throws {
        let output = try runner.run(Self.tar, ["-xzf", archive.path, "-C", destination.path])
        guard output.succeeded else { throw UpdateError.unpack(output.failure) }
        let entries = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        // attributesOfItem은 링크를 따라가지 않는다
        guard entries == [name],
              try FileManager.default.attributesOfItem(atPath: destination.appending(path: name).path)[.type]
                as? FileAttributeType == .typeDirectory
        else {
            throw UpdateError.unpack("최상위에 설치된 번들과 같은 이름의 앱 하나만 있어야 합니다")
        }
    }

    /// 번들의 서명이 온전하고 식별자와 서명 인증서가 고정한 것과 같은지 확인한다
    /// 요구사항 언어는 SHA-1만 받으므로 인증서를 `scratch`에 꺼내 SHA-256도 비교한다
    func verifySignature(of bundle: URL, identifier: String, scratch: URL) throws {
        // 식별자는 요구사항 문장에 그대로 들어가므로 따옴표 등이 섞이면 쓰지 않는다
        guard Self.isSafeIdentifier(identifier) else {
            throw UpdateError.installed("식별자 형식이 틀렸습니다")
        }
        let requirement = "-R=identifier \"\(identifier)\" and certificate leaf = H\"\(options.signer.sha1)\""
        let verified = try runner.run(Self.codesign, ["--verify", "--deep", "--strict", requirement, bundle.path])
        guard verified.succeeded else { throw UpdateError.signature(verified.failure) }

        let prefix = scratch.appending(path: "certificate-").path
        let extracted = try runner.run(
            Self.codesign, ["--display", "--extract-certificates=\(prefix)", bundle.path]
        )
        guard extracted.succeeded else { throw UpdateError.signature(extracted.failure) }
        let leaf: Data
        do {
            leaf = try Data(contentsOf: URL(filePath: prefix + "0"))
        } catch {
            throw UpdateError.signature("서명 인증서를 읽지 못함: \(error)")
        }
        guard SHA256.hash(data: leaf).hexString == options.signer.sha256 else {
            throw UpdateError.signature("서명 인증서의 SHA-256이 다릅니다")
        }
    }

    /// 비어 있지 않고 영문·숫자·`.`·`-`·`_`만 있는지
    private static func isSafeIdentifier(_ identifier: String) -> Bool {
        !identifier.isEmpty && identifier.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "_"): true
            default: false
            }
        }
    }

    /// 번들의 버전이 안내와 같고 지금 버전보다 높은지 확인한다 (옛 묶음을 새 버전으로 속이는 것을 막는다)
    private func verifyVersion(of bundle: URL, expected: SemanticVersion) throws {
        let found: String
        switch try plistValue(bundle, key: "CFBundleShortVersionString") {
        case let .value(value): found = value
        case let .unreadable(reason): throw UpdateError.unpack(reason)
        }
        guard let version = SemanticVersion(found), version == expected, version > options.currentVersion else {
            throw UpdateError.version(
                expected: expected.description, found: found, current: options.currentVersion.description
            )
        }
    }

    /// `Info.plist`에서 값을 읽은 결과. 읽지 못한 이유를 어떤 오류로 볼지는 부른 쪽이 정한다
    enum PlistValue: Equatable {
        case value(String)
        case unreadable(String)
    }

    /// 번들 `Info.plist`의 문자열 값
    func plistValue(_ bundle: URL, key: String) throws -> PlistValue {
        let plist = bundle.appending(path: "Contents/Info.plist").path
        let output = try runner.run(Self.plutil, ["-extract", key, "raw", "-o", "-", plist])
        return output.succeeded
            ? .value(output.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            : .unreadable("\(key): \(output.failure)")
    }

    /// 설치된 번들을 `backup`으로 옮기고 새 번들을 그 자리에 놓는다. 놓지 못하면 옛 번들을 되돌린다
    /// `rename`은 테스트에서 실패를 주입할 때만 바꾼다
    static func swap(
        installed: URL, fresh: URL, backup: URL,
        rename: (URL, URL) throws -> Void = BundleInstaller.renameItem
    ) throws {
        do {
            try rename(installed, backup)
        } catch {
            throw UpdateError.replace(error)
        }
        do {
            try rename(fresh, installed)
        } catch let failure {
            do {
                try rename(backup, installed)
            } catch {
                throw UpdateError.notRestored(kept: backup, source: error)
            }
            throw UpdateError.replace(failure)
        }
    }

    /// 이름만 바꾼다. `FileManager.moveItem`은 볼륨이 다르면 복사로 바뀌므로 쓰지 않는다
    static func renameItem(_ source: URL, _ destination: URL) throws {
        guard rename(source.path, destination.path) == 0 else { throw posixError() }
    }

    /// mkstemp·mkdtemp에 넘길 이름 틀
    private static func temporaryTemplate(in parent: URL) -> [CChar] {
        Array(parent.appending(path: temporaryPrefix + "XXXXXX").path.utf8CString)
    }

    /// 방금 실패한 시스템 호출의 오류
    private static func posixError() -> any Error {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
