import Foundation

/// 업데이트 실패. 글(`description`)은 기록용이고 화면 문구가 아니다
public enum UpdateError: Error, Sendable, CustomStringConvertible {
    /// 연결·시간 초과 등 통신 실패. 설명에는 주소를 싣지 않는다
    case network(String)
    /// 서버가 성공이 아닌 상태로 답했다
    case status(Int)
    /// https가 아닌 주소 (http는 호출하는 쪽이 허용했을 때만 받는다)
    case insecureURL(String)
    /// 안내 파일의 형식이 틀렸거나 이 플랫폼의 항목이 없다
    case manifest(String)
    /// 받을 수 있는 크기를 넘었다
    case tooLarge(limit: UInt64)
    /// 받은 크기가 안내와 다르다. 안내보다 커서 도중에 멈췄으면 actual은 그때까지 받은 크기다
    case sizeMismatch(expected: UInt64, actual: UInt64)
    /// 받은 파일의 SHA-256이 안내와 다르다
    case hashMismatch
    /// 묶음을 풀지 못했거나 안의 구성이 다르다
    case unpack(String)
    /// 서명이 깨졌거나 서명 주체·식별자가 고정한 것과 다르다
    case signature(String)
    /// 번들의 버전이 안내와 다르거나 지금 버전보다 높지 않다
    case version(expected: String, found: String, current: String)
    /// 설치된 번들의 정보를 읽지 못했다
    case installed(String)
    /// 관리자 권한 없이는 번들을 바꿀 수 없다
    case notWritable(URL)
    /// 바꾸지 못했고 설치된 번들은 원래 자리에 그대로 있다
    case replace(any Error)
    /// 바꾸지 못했고 옛 번들을 되돌리지도 못했다. 옛 번들은 `kept`에 있으므로 사용자에게 위치를 알려야 한다
    case notRestored(kept: URL, source: any Error)
    /// 임시 파일이나 외부 명령 실행 실패
    case io(any Error)

    public var description: String {
        switch self {
        case let .network(reason): "통신 실패: \(reason)"
        case let .status(code): "서버가 \(code)(으)로 답했습니다"
        case let .insecureURL(url): "허용하지 않는 주소입니다: \(url)"
        case let .manifest(reason): "안내 파일을 읽을 수 없습니다: \(reason)"
        case let .tooLarge(limit): "크기가 상한 \(limit)바이트를 넘습니다"
        case let .sizeMismatch(expected, actual): "받은 크기가 다릅니다: 안내 \(expected), 실제 \(actual)"
        case .hashMismatch: "받은 파일의 SHA-256이 안내와 다릅니다"
        case let .unpack(reason): "묶음을 풀 수 없습니다: \(reason)"
        case let .signature(reason): "코드 서명이 맞지 않습니다: \(reason)"
        case let .version(expected, found, current):
            "버전이 맞지 않습니다: 안내 \(expected), 번들 \(found), 지금 \(current)"
        case let .installed(reason): "설치된 번들을 읽을 수 없습니다: \(reason)"
        case let .notWritable(bundle): "설치 폴더에 쓸 수 없습니다: \(bundle.path)"
        case let .replace(error): "번들을 바꾸지 못해 원래대로 두었습니다: \(error)"
        case let .notRestored(kept, source):
            "번들을 바꾸지 못했고 옛 번들이 \(kept.path)에 남았습니다: \(source)"
        case let .io(error): "파일 또는 명령 실행 실패: \(error)"
        }
    }
}
