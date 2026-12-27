import CoreGraphics

/// 모든 입력을 왼쪽 위 원점의 원본 픽셀 크기로 배치한다.
public enum ImageComposition {
    public enum Alignment: CaseIterable, Sendable { case start, center, end }
    public enum Comparison: Equatable, Sendable {
        case sideBySide
        case slider(Double)
        case difference(UInt8)
    }

    /// 결과 버퍼의 과도한 할당을 막고 비교할 때 같은 색 공간·바이트 순서를 쓴다.
    private static func bitmap(_ width: Int, _ height: Int) -> CGContext? {
        guard width > 0, height > 0, width <= 100_000_000 / height,
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        return context
    }

    /// 각 이미지의 진행 방향 길이를 누적하고 나머지 축을 정렬한다.
    public static func stitch(_ images: [CGImage], vertical: Bool, alignment: Alignment = .start,
                              spacing: Int = 0, background: RGBAColor? = nil) -> CGImage? {
        guard images.count >= 2, spacing >= 0, spacing <= 100_000_000 / images.count else { return nil }
        let across = images.map { vertical ? $0.width : $0.height }.max() ?? 0
        var length = (images.count - 1) * spacing
        for image in images {
            length += vertical ? image.height : image.width
            guard length <= 100_000_000 else { return nil }
        }
        guard let context = bitmap(vertical ? across : length, vertical ? length : across) else { return nil }
        if let background {
            context.setFillColor(background.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        }
        var position = 0
        for image in images {
            guard !Task.isCancelled else { return nil }
            let margin = across - (vertical ? image.width : image.height)
            let offset = switch alignment {
            case .start: 0
            case .center: margin / 2
            case .end: margin
            }
            draw(image, x: vertical ? offset : position, y: vertical ? position : offset, in: context)
            position += (vertical ? image.height : image.width) + spacing
        }
        return context.makeImage()
    }

    /// 슬라이더 왼쪽은 원본, 오른쪽은 변경 이미지다. 이미지가 없는 부분은 투명하다.
    public static func compare(_ original: CGImage, _ changed: CGImage, mode: Comparison) -> CGImage? {
        if mode == .sideBySide { return stitch([original, changed], vertical: false) }
        let width = max(original.width, changed.width)
        let height = max(original.height, changed.height)
        guard let context = bitmap(width, height) else { return nil }
        draw(original, in: context)
        switch mode {
        case .sideBySide: break
        case .slider(let position):
            guard position.isFinite else { return nil }
            let x = Int((min(1, max(0, position)) * Double(width)).rounded())
            let right = CGRect(x: x, y: 0, width: width - x, height: height)
            context.clip(to: right)
            context.clear(right)
            draw(changed, in: context)
        case .difference(let tolerance):
            guard let other = bitmap(width, height) else { return nil }
            draw(changed, in: other)
            guard let left = context.data?.assumingMemoryBound(to: UInt8.self),
                  let right = other.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            for row in 0..<height {
                guard !Task.isCancelled else { return nil }
                let start = row * width * 4
                for index in stride(from: start, to: start + width * 4, by: 4) {
                    highlight(left + index, right + index, tolerance: Int(tolerance))
                }
            }
        }
        return context.makeImage()
    }

    /// 미리 곱한 RGBA 각 채널의 차이 중 하나라도 허용치를 초과하면 분홍색으로 강조한다.
    private static func highlight(_ a: UnsafeMutablePointer<UInt8>, _ b: UnsafePointer<UInt8>, tolerance: Int) {
        for channel in 0..<4 where abs(Int(a[channel]) - Int(b[channel])) > tolerance {
            a[0] = 255
            a[1] = 32
            a[2] = 96
            a[3] = 255
            return
        }
        let gray = UInt8((Int(a[0]) + Int(a[1]) + Int(a[2])) / 5)
        a[0] = gray
        a[1] = gray
        a[2] = gray
    }

    /// 원본 크기를 고정해 서로 다른 배율의 입력도 리샘플링하지 않는다.
    private static func draw(_ image: CGImage, x: Int = 0, y: Int = 0, in context: CGContext) {
        DocumentRenderer.drawImage(image, in: CGRect(x: x, y: y, width: image.width, height: image.height), ctx: context)
    }
}
