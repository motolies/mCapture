import CoreGraphics
import Testing
@testable import MCaptureCore

@Suite("편집 결과 인식")
struct EditedRecognitionTests {
    @Test func 크롭_뒤의_주석을_인식하고_왼쪽_위_기준으로_좌표를_돌려준다() async throws {
        let context = try #require(CGContext(
            data: nil, width: 1000, height: 700, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1000, height: 700))
        let image = try #require(context.makeImage())
        let style = AnnotationStyle(color: RGBAColor(red: 0, green: 0, blue: 0), size: .large, fontScale: 1.5)
        let state = EditState(crop: CGRect(x: 100, y: 200, width: 800, height: 400), annotations: [
            Annotation(shape: .text(origin: CGPoint(x: 130, y: 230), string: "Hello World"), style: style),
            Annotation(shape: .text(origin: CGPoint(x: 130, y: 30), string: "Hidden"), style: style),
        ])
        let rendered = try #require(DocumentRenderer.render(image: image, state: state, scale: 1))
        let result = try await TextRecognizer.recognize(SendableImage(rendered))
        #expect(result.lines.joined().contains("Hello"))
        #expect(!result.lines.joined().contains("Hidden"))
        #expect(result.lines.count == result.lineBounds.count)
        let box = try #require(result.lineBounds.first)
        #expect(box.minX < 60)
        #expect(box.midY < 130)
    }
}
