import AppKit

/// 픽셀 단위 선택만 보관한다. 이전 이미지와 저장 세션은 참조하지 않는다.
struct CaptureRegion: Equatable {
    let id: CGDirectDisplayID
    let width: Int
    let height: Int
    let scale: CGFloat
    let rect: CGRect

    /// 재연결·해상도 변경·경계 이탈 시 다른 영역으로 대체하지 않는다.
    func matches(id: CGDirectDisplayID?, width: Int, height: Int, scale: CGFloat) -> Bool {
        self.id == id && self.width == width && self.height == height && self.scale == scale
            && !rect.isEmpty && CGRect(x: 0, y: 0, width: width, height: height).contains(rect)
    }
}

@MainActor
final class CaptureCountdown {
    private let label = NSTextField(labelWithString: "")
    private let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 230, height: 48),
                                styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
                                backing: .buffered, defer: false)
    var onCancel: (() -> Void)?

    /// 다른 앱의 메뉴를 닫지 않도록 포커스를 가져오지 않는다.
    init() {
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.animationBehavior = .none
        let cancel = NSButton(title: "취소", target: self, action: #selector(cancelCountdown))
        label.frame = CGRect(x: 16, y: 14, width: 140, height: 20)
        label.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        cancel.frame = CGRect(x: 150, y: 7, width: 72, height: 32)
        panel.contentView?.addSubview(label)
        panel.contentView?.addSubview(cancel)
    }

    @objc private func cancelCountdown() { onCancel?() }

    /// 화면 합성기가 안내 창을 제거한 후에만 캡처를 진행한다.
    func show(title: String, seconds: Int, screen: NSScreen?) async throws {
        guard seconds > 0 else { return }
        let bounds = screen?.visibleFrame ?? .zero
        panel.setFrameOrigin(CGPoint(x: bounds.midX - 115, y: bounds.minY + 64))
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        try await Self.wait(seconds: seconds) { label.stringValue = "\(title) · \($0)초 후" }
        panel.orderOut(nil)
        try await Task.sleep(for: .milliseconds(120))
    }

    static func wait(seconds: Int, tick: (Int) -> Void) async throws {
        for count in stride(from: seconds, through: 1, by: -1) {
            try Task.checkCancellation()
            tick(count)
            try await Task.sleep(for: .seconds(1))
        }
    }
}
