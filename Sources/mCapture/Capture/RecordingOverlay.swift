import AppKit
import MCaptureCore

/// 녹화 범위를 알리는 딤·테두리와 컨트롤 바. 모든 창은 녹화 결과에서 제외해야 한다
@MainActor
final class RecordingOverlay {
    private let target: CGDirectDisplayID?
    /// 녹화하는 범위의 전역 좌표
    let recordedFrame: CGRect
    private let style: RecordingRegionStyle
    private let bar = RecordingControlBar()
    private var regionPanel: NSPanel?
    private var otherPanels: [NSPanel] = []
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?

    /// 녹화에 찍히면 안 되는 창 번호
    var windowIDs: [CGWindowID] {
        ([bar, regionPanel].compactMap { $0 } + otherPanels).map { CGWindowID($0.windowNumber) }
    }

    /// rect는 화면 왼쪽 위 원점의 로컬 포인트. nil이면 전체 화면 녹화
    init(screen: NSScreen, rect: CGRect?, style: RecordingRegionStyle) {
        target = screen.displayID
        self.style = style
        let hole = rect.map { RecordingLayout.hole(region: $0, screen: screen.frame) }
        recordedFrame = hole ?? screen.frame
        if let hole, style != .none {
            regionPanel = Self.panel(frame: screen.frame, hole: hole, dims: style == .dimBorder)
        }
        bar.setFrameOrigin(RecordingLayout.barOrigin(hole: hole, visible: screen.visibleFrame, size: bar.frame.size))
        bar.onStop = { [weak self] in self?.onStop?() }
        bar.onCancel = { [weak self] in self?.onCancel?() }
    }

    func show() {
        regionPanel?.orderFrontRegardless()
        bar.orderFrontRegardless()
        screensChanged()
    }

    func update(_ status: RecordingStatus) { bar.update(status) }

    func close() {
        ([bar, regionPanel].compactMap { $0 } + otherPanels).forEach { $0.orderOut(nil) }
        otherPanels = []
    }

    /// 분리된 화면의 딤 창은 시스템이 남은 화면으로 옮기므로, 구성이 바뀌면 다른 화면의 창을 다시 만든다.
    func screensChanged() {
        otherPanels.forEach { $0.orderOut(nil) }
        otherPanels = style == .dimBorder
            ? NSScreen.screens.filter { $0.displayID != target }.map { Self.panel(frame: $0.frame, hole: nil, dims: true) }
            : []
        otherPanels.forEach { $0.orderFrontRegardless() }
    }

    /// 클릭을 통과시키는 투명 창. 메뉴 막대는 덮고 메뉴바 항목과 컨트롤 바보다는 아래에 둔다.
    private static func panel(frame: CGRect, hole: CGRect?, dims: Bool) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .mainMenu
        panel.ignoresMouseEvents = true
        panel.configureForRecording()
        panel.contentView = RecordingRegionView(
            frame: CGRect(origin: .zero, size: frame.size), hole: hole?.offsetBy(dx: -frame.minX, dy: -frame.minY), dims: dims
        )
        panel.setFrame(frame, display: true)
        return panel
    }
}

extension NSPanel {
    /// 녹화 표시 창의 공통 설정. 모든 Space에 보이고 앱을 전환해도 숨지 않는다
    func configureForRecording() {
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }
}

/// 구멍 밖을 어둡게 하고 구멍 바로 바깥에 2pt 테두리를 그린다
private final class RecordingRegionView: NSView {
    private let hole: CGRect?
    private let dims: Bool

    init(frame: CGRect, hole: CGRect?, dims: Bool) {
        self.hole = hole
        self.dims = dims
        super.init(frame: frame)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        if dims {
            let path = NSBezierPath(rect: bounds)
            if let hole { path.appendRect(hole) }
            path.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(0.25).setFill()
            path.fill()
        }
        if let hole {
            let border = NSBezierPath(rect: hole.insetBy(dx: -1, dy: -1))
            border.lineWidth = 2
            NSColor.systemRed.setStroke()
            border.stroke()
        }
    }
}

/// 진행 상태와 중지·취소 버튼. 녹화 중인 앱의 포커스를 가져오지 않고, 배경을 끌어 옮길 수 있다
private final class RecordingControlBar: NSPanel {
    private let label = NSTextField(labelWithString: "")
    private let stop = FirstClickButton()
    private let cancel = FirstClickButton()
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?

    init() {
        let size = CGSize(width: 256, height: 44)
        super.init(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .statusBar
        configureForRecording()
        isMovableByWindowBackground = true
        let background = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 10
        background.layer?.masksToBounds = true
        label.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        label.frame = CGRect(x: 14, y: 12, width: 98, height: 20)
        background.addSubview(label)
        for (index, (button, title, action)) in [(stop, "중지", #selector(stopClicked)), (cancel, "취소", #selector(cancelClicked))].enumerated() {
            button.title = title
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
            button.frame = CGRect(x: 114 + index * 68, y: 6, width: 64, height: 32)
            background.addSubview(button)
        }
        contentView = background
        update(.preparing)
    }

    override var canBecomeKey: Bool { false }

    /// 녹화가 시작되기 전의 중지는 저장할 것이 없으므로 취소만 누를 수 있게 한다.
    func update(_ status: RecordingStatus) {
        label.stringValue = status.label
        if case .recording = status { stop.isEnabled = true } else { stop.isEnabled = false }
        cancel.isEnabled = status != .finishing(cancelled: true)
    }

    @objc private func stopClicked() { onStop?() }
    @objc private func cancelClicked() { onCancel?() }
}

/// 키 창이 아니어도 첫 클릭에 바로 눌리는 버튼
private final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
