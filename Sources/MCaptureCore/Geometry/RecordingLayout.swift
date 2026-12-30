import CoreGraphics

/// 녹화 영역 표시와 컨트롤 바의 위치 계산. 결과는 AppKit 전역 좌표(왼쪽 아래 원점, 위쪽이 maxY)
public enum RecordingLayout {
    /// 화면의 왼쪽 위를 원점으로 하는 로컬 포인트 영역을 전역 좌표의 구멍 사각형으로 바꾼다
    public static func hole(region: CGRect, screen: CGRect) -> CGRect {
        RectMath.flipped(region, height: screen.height).offsetBy(dx: screen.minX, dy: screen.minY)
    }

    /// 컨트롤 바의 원점. 영역 아래 → 위 → 영역 안쪽 하단 순으로 사용 영역에 들어가는 곳을 고른다
    /// 구멍이 없으면(전체 화면 녹화) 사용 영역 하단 가운데에 둔다
    public static func barOrigin(hole: CGRect?, visible: CGRect, size: CGSize, gap: CGFloat = 10) -> CGPoint {
        let anchor = hole ?? visible
        let below = anchor.minY - gap - size.height
        let above = anchor.maxY + gap
        let fits = { (y: CGFloat) in y >= visible.minY && y + size.height <= visible.maxY }
        let y = hole == nil ? anchor.minY + gap : [below, above].first(where: fits) ?? anchor.minY + gap
        return CGPoint(
            x: max(visible.minX, min((anchor.midX - size.width / 2).rounded(), visible.maxX - size.width)),
            y: max(visible.minY, min(y.rounded(), visible.maxY - size.height))
        )
    }
}
