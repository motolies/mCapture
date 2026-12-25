import Foundation

/// 믿는 서명 인증서의 지문. 번들의 서명 인증서(leaf)가 둘 모두와 맞아야 한다
public struct UpdateSigner: Sendable, Equatable {
    /// 대문자 16진수 40자. codesign 요구사항 문장에 들어간다
    public let sha1: String
    /// 대문자 16진수 64자. 꺼낸 인증서와 직접 비교한다
    public let sha256: String

    /// 릴리스에 서명하는 인증서. packaging/signing-identity.json과 같아야 하며 테스트가 이를 고정한다
    /// (Swift에는 컴파일 때 파일을 넣는 기능이 없어 상수로 둔다)
    public static let pinned = UpdateSigner(
        sha1: "C7AF2071E69B794A6E6D2FA0B48B5304828F3C46",
        sha256: "61C2E21E0483B89F76DA93BAB48B7851B3BB8DFDF5B0E4CB5F8363B75877A323"
    )

    /// 16진수 지문으로 만든다. 길이나 글자가 틀리면 nil
    public init?(sha1: String, sha256: String) {
        guard Self.isHex(sha1, count: 40), Self.isHex(sha256, count: 64) else { return nil }
        self.sha1 = sha1.uppercased()
        self.sha256 = sha256.uppercased()
    }

    /// 고정 파일(signing-identity.json)의 내용에서 읽는다. 형식 번호가 1이 아니거나 지문이 틀리면 nil
    public init?(identityJSON: Data) {
        guard let identity = try? JSONDecoder().decode(Identity.self, from: identityJSON),
              identity.schemaVersion == 1 else { return nil }
        self.init(sha1: identity.sha1, sha256: identity.sha256)
    }

    /// 고정 파일에서 업데이터가 쓰는 부분
    private struct Identity: Decodable {
        let schemaVersion: Int
        let sha1: String
        let sha256: String
    }

    /// 길이가 맞는 ASCII 16진수 문자열인지. `isHexDigit`은 전각 글자도 받아들여 바이트로 본다
    static func isHex(_ text: String, count: Int) -> Bool {
        text.utf8.count == count && text.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "a")...UInt8(ascii: "f"),
                 UInt8(ascii: "A")...UInt8(ascii: "F"): true
            default: false
            }
        }
    }
}
