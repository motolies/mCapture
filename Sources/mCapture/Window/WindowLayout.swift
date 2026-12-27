import Foundation
import MCaptureCore

/// 모든 프레임은 AppKit 전역 좌표다. 다음 화면은 창과 가장 많이 겹치는 화면을 기준으로 고른다.
enum WindowLayout: String, CaseIterable {
    case centerWindow, leftHalf, rightHalf, topHalf, bottomHalf
    case topLeft, topRight, bottomLeft, bottomRight, maximizeWindow, nextDisplay

    func destination(for frame: CGRect, screens: [CGRect], pointer: CGRect) -> CGRect? {
        guard self == .nextDisplay else { return pointer }
        guard screens.count > 1 else { return nil }
        func overlap(_ i: Int) -> CGFloat {
            let rect = screens[i].intersection(frame)
            return rect.isNull ? 0 : rect.width * rect.height
        }
        let index = screens.indices.max { overlap($0) < overlap($1) } ?? 0
        return screens[(index + 1) % screens.count]
    }

    /// 홀수 너비·높이는 경계를 한 번만 반올림해 빈 줄과 겹침을 막는다.
    func frame(_ current: CGRect, in area: CGRect, keepSize: Bool = false) -> CGRect {
        if self == .centerWindow || self == .nextDisplay {
            return WindowCentering.frame(centering: current, in: area, oversize: keepSize ? .keepSize : .shrinkToFit)
        }
        let right = [.rightHalf, .topRight, .bottomRight].contains(self)
        let bottom = [.bottomHalf, .bottomLeft, .bottomRight].contains(self)
        let left = [.leftHalf, .topLeft, .bottomLeft].contains(self)
        let top = [.topHalf, .topLeft, .topRight].contains(self)
        let width = right ? area.maxX - area.midX.rounded() : left ? area.midX.rounded() - area.minX : area.width
        let height = bottom ? area.midY.rounded() - area.minY : top ? area.maxY - area.midY.rounded() : area.height
        let size = keepSize ? current.size : CGSize(width: width, height: height)
        // 앱의 최소 크기로 인해 절반보다 커지면 바깥 변을 맞추고 제목 막대를 보존한다.
        let x = right ? max(area.minX, area.maxX - size.width) : area.minX
        let y = bottom ? min(area.minY, area.maxY - size.height) : area.maxY - size.height
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}
