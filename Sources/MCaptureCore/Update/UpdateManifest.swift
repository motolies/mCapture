import Foundation

/// 안내 파일이 가리키는 새 버전 하나. `AppUpdater.check()`가 만들고 `AppUpdater.install(_:)`에 그대로 넘긴다
public struct UpdateRelease: Sendable, Equatable {
    public let version: SemanticVersion
    /// 변경 안내. 없으면 비어 있다
    public let notes: String
    let url: String
    let sha256: String
    let size: UInt64
}

/// 안내 파일(`latest.json`) 읽기. 모르는 필드는 무시한다
enum UpdateManifest {
    /// 읽을 수 있는 안내 파일 형식의 번호
    private static let schemaVersion = 1

    /// 형식 번호. 번호가 다르면 나머지 모양을 믿을 수 없어 먼저 읽는다
    private struct Schema: Decodable {
        let schemaVersion: Int
    }

    /// 형식 번호 1의 내용
    private struct Content: Decodable {
        let version: String
        let notes: String?
        let platforms: [String: Asset]
    }

    /// 플랫폼 하나의 묶음
    private struct Asset: Decodable {
        let url: String
        let sha256: String
        let size: UInt64
    }

    /// 안내 파일에서 `platform`의 항목을 읽는다. 실패는 모두 `UpdateError.manifest`
    static func parse(_ body: Data, platform: String) throws -> UpdateRelease {
        let schema = try decode(Schema.self, from: body)
        guard schema.schemaVersion == schemaVersion else {
            throw UpdateError.manifest("모르는 형식 번호 \(schema.schemaVersion)")
        }
        let content = try decode(Content.self, from: body)
        guard let version = SemanticVersion(content.version) else {
            throw UpdateError.manifest("버전이 X.Y.Z 형식이 아닙니다: \(content.version)")
        }
        guard let asset = content.platforms[platform] else {
            throw UpdateError.manifest("\(platform) 항목이 없습니다")
        }
        guard UpdateSigner.isHex(asset.sha256, count: 64) else {
            throw UpdateError.manifest("sha256이 16진수 64자가 아닙니다")
        }
        return UpdateRelease(
            version: version, notes: content.notes ?? "",
            url: asset.url, sha256: asset.sha256, size: asset.size
        )
    }

    private static func decode<T: Decodable>(_ type: T.Type, from body: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: body)
        } catch {
            throw UpdateError.manifest(String(describing: error))
        }
    }
}
