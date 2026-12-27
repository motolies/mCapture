import CoreGraphics
import Foundation
import Testing
@testable import MCaptureCore

/// 좌표와 채널별 허용치를 검증할 작은 sRGB 비트맵을 만든다.
private func bitmap(_ width: Int, _ height: Int, _ hex: String) throws -> CGImage {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let color = try #require(RGBAColor(hex: hex))
    context.setFillColor(color.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(context.makeImage())
}

private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> String? {
    ImageSampler.color(at: CGPoint(x: x, y: y), in: image)?.hex
}

@Suite("이미지 도구")
struct ImageCompositionTests {
    @Test func 세로_정렬과_간격_순서_투명도() throws {
        let red = try bitmap(4, 2, "FF0000")
        let blue = try bitmap(2, 3, "0000FF")
        let combined = try #require(ImageComposition.stitch([red, blue], vertical: true, alignment: .center, spacing: 1))
        #expect(combined.width == 4 && combined.height == 6)
        #expect(pixel(combined, 0, 0) == "#FF0000")
        #expect(pixel(combined, 2, 2) == "#00000000")
        #expect(pixel(combined, 0, 3) == "#00000000")
        #expect(pixel(combined, 1, 3) == "#0000FF")
        #expect(pixel(combined, 3, 5) == "#00000000")
        let horizontal = try #require(ImageComposition.stitch(
            [blue, red], vertical: false, alignment: .end, spacing: 2, background: RGBAColor(hex: "FFFFFF")
        ))
        #expect(horizontal.width == 8 && horizontal.height == 3)
        #expect(pixel(horizontal, 0, 0) == "#0000FF")
        #expect(pixel(horizontal, 4, 0) == "#FFFFFF")
        #expect(pixel(horizontal, 4, 1) == "#FF0000")
        #expect(ImageComposition.stitch([red, blue], vertical: true, spacing: .max) == nil)
    }

    @Test func 비교_크기가_달라도_왼쪽_위에_맞추고_슬라이더가_빈_영역을_지운다() throws {
        let red = try bitmap(4, 4, "FF0000")
        let blue = try bitmap(3, 2, "0000FF")
        let pair = try #require(ImageComposition.compare(red, blue, mode: .sideBySide))
        #expect(pair.width == 7 && pair.height == 4)
        #expect(pixel(pair, 4, 0) == "#0000FF")
        #expect(pixel(pair, 4, 2) == "#00000000")
        let split = try #require(ImageComposition.compare(red, blue, mode: .slider(0.5)))
        #expect(pixel(split, 1, 0) == "#FF0000")
        #expect(pixel(split, 2, 0) == "#0000FF")
        #expect(pixel(split, 2, 2) == "#00000000")
        #expect(pixel(split, 3, 0) == "#00000000")
    }

    @Test func 차이가_허용치를_초과하거나_한쪽에만_있는_픽셀을_강조한다() throws {
        let original = try bitmap(3, 3, "000000")
        let changed = try bitmap(3, 2, "00000A")
        let included = try #require(ImageComposition.compare(original, changed, mode: .difference(10)))
        #expect(pixel(included, 1, 0) == "#000000")
        #expect(pixel(included, 1, 2) == "#FF2060")
        let excluded = try #require(ImageComposition.compare(original, changed, mode: .difference(9)))
        #expect(pixel(excluded, 1, 0) == "#FF2060")
    }
}

@Suite("개인정보 가리기")
struct PrivacyDetectorTests {
    @Test func 한_줄의_여러_후보를_원래_순서대로_찾는다() {
        let text = "문의 abc+test@example.com, 010-1234-5678, 901231-1234567, 1234 5678 1234 5678"
        let candidates = PrivacyDetector.matches(in: text)
        #expect(candidates.map { $0.0 } == [.email, .phone, .resident, .card])
        #expect(candidates.map { String(text[$0.1]) } == ["abc+test@example.com", "010-1234-5678", "901231-1234567", "1234 5678 1234 5678"])
        #expect(PrivacyDetector.matches(in: "02-123-4567").first?.0 == .phone)
        #expect(PrivacyDetector.matches(in: "+82 10 1234 5678").first?.0 == .phone)
        #expect(PrivacyDetector.matches(in: "2026-12-27 09:20").isEmpty)
    }

    @Test func 불투명_가리기가_크롭과_주석_위에_적용되고_한꺼번에_취소된다() throws {
        let base = try bitmap(100, 100, "FFFFFF")
        let crop = CGRect(x: 40, y: 40, width: 50, height: 50)
        let style = AnnotationStyle(color: RGBAColor(red: 1, green: 0, blue: 0), size: .medium)
        let line = Annotation(shape: .line(start: crop.origin, end: CGPoint(x: 90, y: 90)), style: style)
        var state = EditState(crop: crop, annotations: [line])
        var history = History<EditState>()
        history.record(state)
        for offset in [10, 30] {
            let candidate = PrivacyCandidate(kind: .card, text: "", bounds: CGRect(x: offset, y: offset, width: 10, height: 10))
            state.add(candidate.annotation(cropOrigin: crop.origin))
        }
        state.bringToFront(id: line.id)
        let rendered = try #require(DocumentRenderer.render(image: base, state: state, scale: 1))
        #expect(pixel(rendered, 15, 15) == "#000000")
        #expect(pixel(rendered, 35, 35) == "#000000")
        #expect(pixel(rendered, 15, 35) == "#FFFFFF")
        #expect(history.undo(current: state)?.annotations == [line])
        #expect(!history.canUndo)
    }
}
