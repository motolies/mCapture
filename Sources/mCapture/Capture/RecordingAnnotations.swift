import AppKit
import MCaptureCore

/// 녹화 영상에 함께 담는 클릭 파동과 키 입력 표시. 창 번호를 녹화의 "찍혀야 하는 창"으로 넘긴다
@MainActor
final class RecordingAnnotations {
    private let clicks: Bool
    private let keys: Bool
    /// 자기 앱 창도 녹화하면 그 위의 입력도 표시한다. 전역 감시에는 자기 앱의 입력이 오지 않는다
    private let includesOwnApp: Bool
    /// 영상에 담기지 않는 창(컨트롤 바)에서 일어난 입력은 표시하지 않는다
    private let ignoredWindowIDs: () -> [CGWindowID]
    private let panel: NSPanel
    private let canvas = CALayer()
    private var badge: CALayer?
    private var badgeTask: Task<Void, Never>?
    private var monitors: [Any] = []

    var windowIDs: [CGWindowID] { [CGWindowID(panel.windowNumber)] }

    /// frame은 녹화하는 범위의 전역 좌표. 표시할 것이 없으면 만들지 않는다
    init?(frame: CGRect, clicks: Bool, keys: Bool, includesOwnApp: Bool, ignoredWindowIDs: @escaping () -> [CGWindowID]) {
        guard clicks || keys else { return nil }
        self.clicks = clicks
        self.keys = keys
        self.includesOwnApp = includesOwnApp
        self.ignoredWindowIDs = ignoredWindowIDs
        panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // 메뉴를 클릭할 때도 파동이 가려지지 않게 펼친 메뉴보다 위에 둔다
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        panel.ignoresMouseEvents = true
        panel.configureForRecording()
        let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
        view.layer = canvas
        view.wantsLayer = true
        panel.contentView = view
        panel.setFrame(frame, display: true)
    }

    /// 녹화 필터가 창을 찾을 수 있게 녹화를 시작하기 전에 띄운다.
    func show() { panel.orderFrontRegardless() }

    /// 녹화가 시작된 뒤부터 입력을 감시한다. 키는 손쉬운 사용 권한이 있을 때만 감시한다.
    func start() {
        guard monitors.isEmpty else { return }
        var events: NSEvent.EventTypeMask = clicks ? [.leftMouseDown, .rightMouseDown, .otherMouseDown] : []
        if keys && AccessibilityPermission.isGranted { events.insert(.keyDown) }
        guard !events.isEmpty else { return }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] in self?.handle($0) }) {
            monitors.append(monitor)
        }
        guard includesOwnApp else { return }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            if let self, !self.ignoredWindowIDs().contains(where: { Int($0) == event.windowNumber }) { self.handle(event) }
            return event
        }) {
            monitors.append(monitor)
        }
    }

    func close() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        badgeTask?.cancel()
        panel.orderOut(nil)
    }

    private func handle(_ event: NSEvent) {
        if event.type == .keyDown {
            if let text = RecordingKeyLabel.text(keyCode: event.keyCode, modifiers: KeyModifiers(event.modifierFlags)) { showKey(text) }
        } else {
            showClick(at: NSEvent.mouseLocation)
        }
    }

    /// 전역 좌표의 점에서 퍼지는 원을 그린다. 녹화 범위 밖이면 그리지 않는다.
    func showClick(at point: CGPoint) {
        guard panel.frame.contains(point) else { return }
        let ring = CAShapeLayer()
        ring.bounds = CGRect(x: 0, y: 0, width: 48, height: 48)
        ring.position = CGPoint(x: point.x - panel.frame.minX, y: point.y - panel.frame.minY)
        ring.path = CGPath(ellipseIn: ring.bounds.insetBy(dx: 2, dy: 2), transform: nil)
        ring.fillColor = NSColor.systemYellow.withAlphaComponent(0.35).cgColor
        ring.strokeColor = NSColor.systemYellow.cgColor
        ring.lineWidth = 3
        // 애니메이션이 끝난 뒤 제거되기 전에 다시 보이지 않도록 본래 값은 투명으로 둔다
        ring.opacity = 0
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.3
        scale.toValue = 1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        // 밝은 화면에서도 보이도록 앞 절반은 진하게 두고 뒤 절반에서 사라지게 한다
        fade.beginTime = 0.25
        fade.duration = 0.25
        fade.fillMode = .backwards
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.5
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        canvas.addSublayer(ring)
        ring.add(group, forKey: nil)
        Task {
            try? await Task.sleep(for: .seconds(0.6))
            ring.removeFromSuperlayer()
        }
    }

    /// 마지막 키 하나를 녹화 범위 하단 가운데에 잠깐 보인다.
    func showKey(_ text: String) {
        badgeTask?.cancel()
        let string = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 22, weight: .semibold), .foregroundColor: NSColor.white,
        ])
        let size = string.size()
        let next = CALayer()
        next.backgroundColor = NSColor.black.withAlphaComponent(0.7).cgColor
        next.cornerRadius = 10
        next.frame = CGRect(x: ((canvas.bounds.width - size.width) / 2 - 16).rounded(), y: min(24, canvas.bounds.height / 8).rounded(),
                            width: size.width.rounded(.up) + 32, height: size.height.rounded(.up) + 16)
        let label = CATextLayer()
        label.string = string
        label.contentsScale = panel.backingScaleFactor
        label.frame = CGRect(x: 16, y: 8, width: size.width.rounded(.up), height: size.height.rounded(.up))
        next.addSublayer(label)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        badge?.removeFromSuperlayer()
        canvas.addSublayer(next)
        CATransaction.commit()
        badge = next
        badgeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.badge?.removeFromSuperlayer()
            self?.badge = nil
        }
    }
}
