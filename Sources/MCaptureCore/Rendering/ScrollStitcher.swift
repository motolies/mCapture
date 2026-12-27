import Foundation
import CoreGraphics

/// 화면의 가로 방향만 축소해 행마다 같은 위치의 픽셀을 비교한다.
public struct ScrollRows: Sendable {
    let rows: [Int]

    init(rows: [Int]) { self.rows = rows }

    /// 스크롤 막대는 내용과 다르게 움직이므로 축소한 오른쪽 끝 4열을 비교에서 뺀다. 좁은 이미지는 전체를 쓴다.
    public init?(_ image: CGImage) {
        let width = min(96, image.width)
        let stride = width * 4
        let compared = image.width < 96 ? stride : stride - 4 * 4
        guard let context = CGContext(data: nil, width: width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = context.data else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: image.height))
        rows = (0..<image.height).map { y in
            var hasher = Hasher()
            hasher.combine(bytes: UnsafeRawBufferPointer(start: bytes.advanced(by: stride * y), count: compared))
            return hasher.finalize()
        }
    }

    /// 커서 깜빡임 등 작은 차이는 정지 상태로 간주한다.
    public func stable(comparedWith other: Self) -> Bool {
        rows.count == other.rows.count && zip(rows, other.rows).filter { $0 != $1 }.count <= rows.count / 50
    }

    public enum Match: Equatable, Sendable {
        case same, uncertain
        /// 아래 방향 이동량과 새 화면에서 이어붙이기를 시작할 행
        case overlap(offset: Int, seam: Int)
    }

    /// 제자리 변화로 인정하는 달라진 행의 비율 한도(1/10). 겹침 구간의 일치 기준(90%)과 같다.
    private static let inPlaceLimit = 10

    /// 아래로 이동했으면 겹침을, 같은 위치에서 일부만 바뀌었으면(늦게 그려지는 밑줄 등) 이동 없는 겹침을 돌려준다.
    /// 이동 없는 겹침은 높이를 늘리지 않고 마지막 화면만 새 화면으로 바꾼다.
    public func match(_ next: Self) -> Match {
        let height = rows.count
        guard height == next.rows.count, height > 0 else { return .uncertain }
        if stable(comparedWith: next) { return .same }
        if let moved = shifted(to: next) { return moved }
        let changed = zip(rows, next.rows).filter { $0 != $1 }.count
        return changed * Self.inPlaceLimit <= height ? .overlap(offset: 0, seam: 0) : .uncertain
    }

    /// 고정 머리글·바닥글과 반복 무늬를 제외한 고유한 행의 이동량으로 후보를 만든다.
    /// 실제 겹치는 구간에서 대부분의 행이 일치할 때만 중간에서 연결하고, 찾지 못하면 nil
    private func shifted(to next: Self) -> Match? {
        let height = rows.count
        var top = 0, end = height
        while top < end && rows[top] == next.rows[top] { top += 1 }
        while end > top && rows[end - 1] == next.rows[end - 1] { end -= 1 }
        let range = top..<end
        func unique(_ values: [Int]) -> [Int: Int] {
            var indices = [Int: Int]()
            for index in range {
                let row = values[index]
                indices[row] = indices[row] == nil ? index : -1
            }
            return indices
        }
        let old = unique(rows), new = unique(next.rows)
        var votes = [Int: Int]()
        for (row, y) in old where y >= 0 {
            if let target = new[row], target >= 0, target < y { votes[y - target, default: 0] += 1 }
        }
        let best = votes.sorted { $0.value > $1.value }
        guard let winner = best.first, winner.value >= 4,
              winner.value > 2 * (best.dropFirst().first?.value ?? 0) else { return nil }
        let shift = winner.key
        let overlap = end - top - shift
        guard overlap >= max(8, height / 10) else { return nil }
        let good = (top..<(end - shift)).filter { rows[$0 + shift] == next.rows[$0] }
        guard good.count * 10 >= overlap * 9 else { return nil }
        return .overlap(offset: shift, seam: good[good.count / 2])
    }
}

/// 마지막 정상 결과를 유지하며 새 프레임의 아래 부분으로만 교체한다.
public actor ScrollStitcher {
    public static let pixelLimit = 100_000_000
    public enum Step: Sendable {
        case same, retry, limit
        case joined(SendableImage)
    }

    private var previous: ScrollRows
    private var output: SendableImage
    private let frameHeight: Int

    public init?(first: SendableImage) {
        let image = first.cgImage
        guard image.height <= Self.pixelLimit / image.width, let rows = ScrollRows(image) else { return nil }
        previous = rows
        output = first
        frameHeight = image.height
    }

    /// 두 번 연속 같은 화면이 관측된 뒤 호출한다.
    public func append(_ frame: SendableImage, rows: ScrollRows) -> Step {
        let image = frame.cgImage
        let old = output.cgImage
        guard image.width == old.width, image.height == frameHeight else { return .retry }
        switch previous.match(rows) {
        case .same: return .same
        case .uncertain: return .retry
        case .overlap(let offset, let seam):
            let height = old.height + offset
            guard height <= Self.pixelLimit / old.width else { return .limit }
            guard let context = CGContext(data: nil, width: old.width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return .limit }
            context.draw(old, in: CGRect(x: 0, y: offset, width: old.width, height: old.height))
            context.clip(to: CGRect(x: 0, y: 0, width: image.width, height: image.height - seam))
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard let joined = context.makeImage() else { return .limit }
            previous = rows
            output = SendableImage(joined)
            return .joined(output)
        }
    }
}
