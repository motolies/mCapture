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

    /// 오른쪽 스크롤 막대가 내용과 다르게 움직여도 겹침을 찾는다.
    @Test func scrollBar() throws {
        /// 문서의 한 구간을 그리고 오른쪽 끝에 막대를 얹는다.
        func frame(offset: Int, bar: Int) throws -> ScrollRows {
            let context = try #require(CGContext(data: nil, width: 400, height: 100, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            for y in 0..<100 {
                context.setFillColor(red: CGFloat(y + offset) / 255, green: 0, blue: 0, alpha: 1)
                context.fill(CGRect(x: 0, y: 99 - y, width: 400, height: 1))
            }
            context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
            context.fill(CGRect(x: 390, y: 100 - bar - 40, width: 10, height: 40))
            let image = try #require(context.makeImage())
            return try #require(ScrollRows(image))
        }
        let first = try frame(offset: 0, bar: 5)
        guard case .overlap(let offset, _) = first.match(try frame(offset: 30, bar: 20)) else {
            Issue.record("스크롤 막대 때문에 겹침을 찾지 못했습니다"); return
        }
        #expect(offset == 30)
        #expect(first.stable(comparedWith: try frame(offset: 0, bar: 20)))
    }

    /// 같은 위치에서 일부 행만 바뀌면 이동 없는 겹침으로 받아들이고, 많이 바뀌면 재시도를 요구한다.
    @Test func inPlaceChange() {
        let base = Array(1...200)
        var few = base, many = base
        for i in 150..<160 { few[i] = 1000 + i }
        for i in 150..<180 { many[i] = 1000 + i }
        #expect(ScrollRows(rows: base).match(ScrollRows(rows: few)) == .overlap(offset: 0, seam: 0))
        #expect(ScrollRows(rows: base).match(ScrollRows(rows: many)) == .uncertain)
    }

    /// 제자리에서 바뀐 화면은 높이를 늘리지 않고 마지막 화면만 바꾸며, 그 뒤의 스크롤도 이어붙인다.
    @Test func inPlaceRendering() async throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        let context = try #require(CGContext(data: nil, width: 40, height: 240, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space, bitmapInfo: info))
        for i in 0..<240 {
            context.setFillColor(red: CGFloat(i) / 255, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: i, width: 40, height: 1))
        }
        let source = try #require(context.makeImage())
        let first = try #require(source.cropping(to: CGRect(x: 0, y: 0, width: 40, height: 100)))
        // 다음 스크롤의 겹침 구간 밖인 위쪽 6행(6%)만 다른 색으로 바꾼다.
        let edit = try #require(CGContext(data: nil, width: 40, height: 100, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space, bitmapInfo: info))
        edit.draw(first, in: CGRect(x: 0, y: 0, width: 40, height: 100))
        edit.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        edit.fill(CGRect(x: 0, y: 84, width: 40, height: 6))
        let changed = try #require(edit.makeImage())

        let stitcher = try #require(ScrollStitcher(first: SendableImage(first)))
        guard case .joined(let replaced) = await stitcher.append(SendableImage(changed), rows: try #require(ScrollRows(changed))) else {
            Issue.record("제자리에서 바뀐 프레임을 받아들이지 않았습니다"); return
        }
        #expect(replaced.cgImage.height == 100)
        let band = CGPoint(x: 3, y: 12)
        #expect(ImageSampler.color(at: band, in: replaced.cgImage) == ImageSampler.color(at: band, in: changed))
        #expect(ImageSampler.color(at: band, in: replaced.cgImage) != ImageSampler.color(at: band, in: first))

        let next = try #require(source.cropping(to: CGRect(x: 0, y: 50, width: 40, height: 100)))
        guard case .joined(let result) = await stitcher.append(SendableImage(next), rows: try #require(ScrollRows(next))) else {
            Issue.record("제자리 변화 뒤의 스크롤을 이어붙이지 못했습니다"); return
        }
        #expect(result.cgImage.height == 150)
        for y in [0, 149] {
            let point = CGPoint(x: 3, y: y)
            #expect(ImageSampler.color(at: point, in: source) == ImageSampler.color(at: point, in: result.cgImage))
        }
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
