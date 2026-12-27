import CoreGraphics
import Testing
@testable import MCaptureCore

struct ScrollStitcherTests {
    /// 고정된 머리글·바닥글은 한 번만 남기고 본문을 연결한다.
    @Test func fixedBands() {
        let first = ScrollRows(rows: [0, 0, 0] + Array(1...80) + [500, 500])
        let next = ScrollRows(rows: [0, 0, 0] + Array(31...110) + [500, 500])
        #expect(first.match(first) == .same)
        #expect(first.match(next) == .overlap(offset: 30, seam: 28))
        #expect(next.match(first) == .uncertain)
        #expect(first.match(ScrollRows(rows: Array(500...584))) == .uncertain)
    }

    /// 반복되는 무늬만으로 이동량을 추측하지 않는다.
    @Test func ambiguous() {
        let rows = Array(repeating: [1, 2, 3, 4], count: 16).flatMap { $0 }
        let moved = Array(rows.dropFirst()) + [1]
        #expect(ScrollRows(rows: rows).match(ScrollRows(rows: moved)) == .uncertain)
    }

    /// 실제 픽셀 결합 방향과 실패 후 재시도를 함께 확인한다.
    @Test func rendering() async throws {
        let context = try #require(CGContext(data: nil, width: 40, height: 240, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for i in 0..<240 {
            context.setFillColor(red: CGFloat(i) / 255, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: i, width: 40, height: 1))
        }
        let source = try #require(context.makeImage())
        let first = try #require(source.cropping(to: CGRect(x: 0, y: 0, width: 40, height: 100)))
        let stitcher = try #require(ScrollStitcher(first: SendableImage(first)))
        let failed = try #require(source.cropping(to: CGRect(x: 0, y: 110, width: 40, height: 100)))
        guard case .retry = await stitcher.append(SendableImage(failed), rows: try #require(ScrollRows(failed))) else {
            Issue.record("겹침이 없는 프레임을 연결했습니다"); return
        }
        let next = try #require(source.cropping(to: CGRect(x: 0, y: 50, width: 40, height: 100)))
        guard case .joined(let result) = await stitcher.append(SendableImage(next), rows: try #require(ScrollRows(next))) else {
            Issue.record("겹치는 프레임 연결 실패"); return
        }
        #expect(result.cgImage.height == 150)
        for y in [0, 50, 75, 149] {
            let point = CGPoint(x: 3, y: y)
            #expect(ImageSampler.color(at: point, in: source) == ImageSampler.color(at: point, in: result.cgImage))
        }
    }
}
