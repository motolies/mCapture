import Foundation

/// 화면에 보여 줄 업데이트 상태. 앱이 하나를 들고 `advance(_:)`로만 옮긴다
public enum UpdateStatus: Sendable, Equatable {
    /// 이 실행은 스스로 업데이트하지 않는다 (공식 빌드가 아니거나 앱 번들 밖에서 실행)
    case disabled
    /// 확인 전이거나 최신이다
    case idle
    case checking
    case downloading(version: String)
    /// 번들을 바꿨다. 다시 시작하면 `version`이 된다. `notes`는 변경 안내이고 없으면 비어 있다
    case ready(version: String, notes: String)
    /// 새 버전이 있지만 설치 폴더에 쓸 수 없어 사용자가 직접 설치해야 한다
    case blocked(version: String)
    /// 확인이나 설치에 실패했다. `message`는 앱이 만든 화면용 안내
    case failed(message: String)

    /// 확인을 끝낸 뒤에도 화면에 남는 상태인지
    public var isShown: Bool {
        switch self {
        case .ready, .blocked: true
        case .disabled, .idle, .checking, .downloading, .failed: false
        }
    }

    /// 다음 상태. 이미 보이는 안내는 새 확인의 진행이나 실패로 지우지 않고, 바꿔 둔 번들은 되돌아가지 않으므로
    /// 재시작 대기는 더 새 버전을 설치했을 때만 바뀐다
    public func advance(_ next: UpdateStatus) -> UpdateStatus {
        switch (self, next) {
        case (.ready, .ready): next
        case (.ready, _): self
        case (.blocked, .checking), (.blocked, .downloading), (.blocked, .failed): self
        default: next
        }
    }

    /// 찾은 버전을 받아야 하는지. 이미 바꿔 둔 버전이 있으면 그보다 새것일 때만 다시 받는다
    public func needsInstall(_ found: SemanticVersion) -> Bool {
        guard case let .ready(version, _) = self else { return true }
        guard let ready = SemanticVersion(version) else { return found.description != version }
        return found > ready
    }
}

/// 업데이트 주소를 정하는 방법
public enum UpdateSource: Sendable, Equatable {
    /// 업데이트하지 않는다
    case disabled
    /// 최신 릴리스의 고정 주소
    case release
    /// 리허설: 개발 변형의 공식 빌드에 따로 준 안내 파일 주소
    case rehearsal(String)

    /// 공식 릴리스 빌드에만 넣는 Info.plist 키. 값은 불리언 true
    public static let officialBuildKey = "MCaptureUpdater"

    /// 공식 릴리스 빌드인지. 불리언 true만 인정하고 문자열 "true"나 숫자 1은 인정하지 않는다
    public static func isOfficialBuild(infoDictionary: [String: Any]?) -> Bool {
        // `as? Bool`은 숫자 1도 true로 바꾸므로 실제 타입을 본다
        guard let value = infoDictionary?[officialBuildKey] as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue
    }

    /// 업데이트 주소를 정한다. 사용 중인 앱(production)에서는 `rehearsalURL`을 부르지 않아
    /// 환경 변수로 주소를 바꿔치기할 수 없다. 환경 변수는 반드시 이 클로저 안에서만 읽는다
    public static func select(
        isOfficialBuild: Bool, variant: AppVariant, rehearsalURL: () -> String?
    ) -> UpdateSource {
        guard isOfficialBuild else { return .disabled }
        switch variant {
        case .production:
            return .release
        case .dev:
            guard let url = rehearsalURL(), !url.isEmpty else { return .disabled }
            return .rehearsal(url)
        }
    }
}

/// 이 실행이 스스로 업데이트하는지와, 한다면 무엇을 어디서 받아 바꿀지
public struct UpdateActivation: Sendable, Equatable {
    /// 최종 판정. 번들이나 지문이 없으면 넘겨받은 값과 상관없이 `disabled`
    public let source: UpdateSource
    /// 바꿀 `.app` 번들. 번들 밖에서 실행 중이면 nil
    public let bundle: URL?
    /// 믿을 서명 인증서
    public let signer: UpdateSigner?

    /// 번들 밖에서 실행 중이거나(`bundle`이 nil) 믿을 지문을 읽을 수 없으면(`signer`가 nil) 끈다
    public init(source: UpdateSource, bundle: URL?, signer: UpdateSigner? = .pinned) {
        self.source = bundle == nil || signer == nil ? .disabled : source
        self.bundle = bundle
        self.signer = signer
    }

    public var isEnabled: Bool { source != .disabled }

    /// 앱이 들고 시작할 상태
    public var initialStatus: UpdateStatus { isEnabled ? .idle : .disabled }

    /// 업데이터에 넘길 옵션. 꺼져 있으면 nil이고, http 주소는 리허설에서만 허용한다
    /// - Parameters:
    ///   - releaseManifestURL: 최신 릴리스의 안내 파일 주소. 리허설이면 쓰지 않는다
    ///   - platform: 안내 파일의 플랫폼 키 (예: `darwin-aarch64`)
    public func options(
        releaseManifestURL: String, platform: String, currentVersion: SemanticVersion, userAgent: String,
        checkTimeout: TimeInterval, downloadTimeout: TimeInterval, maxArchiveBytes: UInt64
    ) -> UpdateOptions? {
        guard let bundle, let signer else { return nil }
        let manifestURL: String
        let allowsHTTP: Bool
        switch source {
        case .disabled: return nil
        case .release: (manifestURL, allowsHTTP) = (releaseManifestURL, false)
        case let .rehearsal(url): (manifestURL, allowsHTTP) = (url, true)
        }
        return UpdateOptions(
            manifestURL: manifestURL, platform: platform, currentVersion: currentVersion, bundle: bundle,
            signer: signer, userAgent: userAgent, allowsHTTP: allowsHTTP, checkTimeout: checkTimeout,
            downloadTimeout: downloadTimeout, maxArchiveBytes: maxArchiveBytes
        )
    }

    /// 실행 파일이 든 `.app` 번들 (`<이름>.app/Contents/MacOS/<실행 파일>`). 그 모양이 아니면 nil
    /// 경로만 보고 디스크는 읽지 않는다
    public static func appBundle(containing executable: URL) -> URL? {
        let parts = executable.pathComponents
        guard parts.count >= 4, Array(parts.suffix(3).prefix(2)) == ["Contents", "MacOS"] else { return nil }
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return app.pathExtension == "app" ? app : nil
    }
}
