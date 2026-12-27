import Foundation
import Vision

/// 인식 결과에 포함된 개인정보 형식과 렌더링 이미지 기준의 가리기 영역.
public struct PrivacyCandidate: Sendable {
    public enum Kind: String, Sendable {
        case email = "이메일"
        case phone = "전화번호"
        case resident = "주민등록번호"
        case card = "카드번호"
    }

    public let kind: Kind
    public let text: String
    public let bounds: CGRect

    /// 크롭 원점을 복원해 문서의 원본 픽셀 좌표로 돌려놓는다.
    public func annotation(cropOrigin: CGPoint) -> Annotation {
        Annotation(
            shape: .redact(bounds.offsetBy(dx: cropOrigin.x, dy: cropOrigin.y), .solid),
            style: AnnotationStyle(color: RGBAColor(red: 0, green: 0, blue: 0), size: .medium)
        )
    }
}

public enum PrivacyDetector {
    /// 번호의 유효성보다 의심되는 형식을 폭넓게 찾는 데 우선순위를 둔다.
    private static let rules: [(PrivacyCandidate.Kind, NSRegularExpression)] = [
        (.email, #"[a-zA-Z0-9._%+-]+\s*@\s*[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}"#),
        (.resident, #"(?<!\d)\d{6}[\s-]?[0-9]\d{6}(?!\d)"#),
        (.card, #"(?<!\d)(?:\d{4}[ -]?){3}\d{4}(?!\d)|(?<!\d)\d{4}[ -]?\d{6}[ -]?\d{5}(?!\d)"#),
        (.phone, #"(?<!\d)(?:\+82[ .-]?0?|0)(?:2|[1-9]\d)[ .-]?\d{3,4}[ .-]?\d{4}(?!\d)"#),
    ].map { ($0, try! NSRegularExpression(pattern: $1)) }

    /// 겹치는 패턴이 있으면 더 긴 번호를 남긴다.
    static func matches(in text: String) -> [(PrivacyCandidate.Kind, Range<String.Index>)] {
        let all = NSRange(text.startIndex..., in: text)
        var found: [(PrivacyCandidate.Kind, NSRange)] = []
        for (kind, regex) in rules {
            for match in regex.matches(in: text, range: all) {
                found.append((kind, match.range))
            }
        }
        var selected: [(PrivacyCandidate.Kind, NSRange)] = []
        for match in found.sorted(by: { $0.1.length > $1.1.length }) {
            if !selected.contains(where: { NSIntersectionRange($0.1, match.1).length > 0 }) {
                selected.append(match)
            }
        }
        return selected.sorted { $0.1.location < $1.1.location }.compactMap { kind, range in
            Range(range, in: text).map { (kind, $0) }
        }
    }

    /// 부분 문자열 위치를 얻지 못하면 해당 줄을 가리도록 미리보기에 표시한다.
    public static func candidates(in image: SendableImage) async throws -> [PrivacyCandidate] {
        let size = CGSize(width: image.cgImage.width, height: image.cgImage.height)
        var result: [PrivacyCandidate] = []
        for observation in try await TextRecognizer.observations(image) {
            guard let recognized = observation.topCandidates(1).first else { continue }
            let text = recognized.string
            for (kind, range) in matches(in: text) {
                let box = recognized.boundingBox(for: range)?.boundingBox ?? observation.boundingBox
                let rect = box.toImageCoordinates(size, origin: .upperLeft)
                let padding = max(2, rect.height * 0.12)
                guard let bounds = RectMath.clamp(rect.insetBy(dx: -padding, dy: -padding).integral,
                                                  to: CGRect(origin: .zero, size: size)) else { continue }
                result.append(PrivacyCandidate(kind: kind, text: String(text[range]), bounds: bounds))
            }
        }
        return result
    }
}
