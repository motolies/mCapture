import AppKit
import MCaptureCore

/// 오버레이에서 고른 것
enum SelectionPick: Sendable {
    /// 드래그 없이 클릭: 디스플레이 전체
    case display
    /// 이미지 픽셀 좌표의 영역
    case area(CGRect)
    /// 창 모드에서 클릭한 창
    case window(CGWindowID)
    /// 확대경 가운데 픽셀 색. asRGB면 "rgb(…)", 아니면 "#RRGGBB"로 복사한다
    case color(RGBAColor, asRGB: Bool)
}

/// 이미지가 없어도 보관할 수 있는 선택 의도. 영역과 색 위치는 뷰의 논리 좌표다.
enum SelectionIntent: Sendable {
    case display
    case area(CGRect)
    case window(CGWindowID)
    case color(at: CGPoint, asRGB: Bool)

    /// 실제 캡처 배율을 적용해 최종 픽셀 영역이나 색상을 계산한다.
    func resolve(in shot: ScreenShot) -> SelectionPick? {
        switch self {
        case .display: return .display
        case .window(let id): return .window(id)
        case .area(let rect):
            let pixels = rect.applying(CGAffineTransform(scaleX: shot.scale, y: shot.scale))
            let bounds = CGRect(x: 0, y: 0, width: shot.image.width, height: shot.image.height)
            return RectMath.clamp(RectMath.pixelRounded(pixels), to: bounds).map(SelectionPick.area)
        case .color(let point, let asRGB):
            let pixel = CGPoint(x: floor(point.x * shot.scale), y: floor(point.y * shot.scale))
            return ImageSampler.color(at: pixel, in: shot.image).map { .color($0, asRGB: asRGB) }
        }
    }
}

/// 영역 선택 결과
struct SelectionResult {
    let shot: ScreenShot
    let pick: SelectionPick
    /// 캡처한 앱 이름 (파일 이름 {app}). 창을 골랐으면 그 창의 앱, 아니면 캡처 전에 쓰던 앱
    var appName: String?

    /// 크롭할 영역. 디스플레이 전체이거나 영역이 아니면 nil
    var rect: CGRect? {
        if case .area(let rect) = pick { return rect }
        return nil
    }
}

/// 디스플레이마다 선택 화면을 띄우고 준비된 이미지와 선택 의도를 결합한다.
@MainActor
final class SelectionOverlayController {
    private static var preparedPanels: [CGDirectDisplayID: OverlayPanel] = [:]
    private let screens: [NSScreen]
    private var shots: [ScreenShot]
    /// 창 모드의 후보 창 (앞에서 뒤 순서). 비어 있으면 영역 모드
    private let windows: [WindowTarget]
    /// 색 모드(컬러 피커): 클릭하면 확대경 가운데 픽셀 색을 고른다
    private let pickingColor: Bool
    private var panels: [OverlayPanel] = []
    private var views: [SelectionView] = []
    /// Sendable 값(화면 순번, 고른 것)만 넘기고 결과 객체는 메인 액터에서 다시 만든다
    private var continuation: CheckedContinuation<(index: Int, pick: SelectionPick)?, Error>?
    private var pending: (index: Int, intent: SelectionIntent)?
    private var captureTask: Task<Void, Never>?
    private var session: UUID?
    private var screenObserver: NSObjectProtocol?
    private var reportedFirstDraw = false

    init(shots: [ScreenShot], windows: [WindowTarget] = [], pickingColor: Bool = false) {
        self.screens = shots.map(\.screen)
        self.shots = shots
        self.windows = windows
        self.pickingColor = pickingColor
    }

    /// 영역 캡처는 이미지가 도착하기 전부터 입력받을 수 있다.
    init(screens: [NSScreen]) {
        self.screens = screens
        self.shots = []
        self.windows = []
        self.pickingColor = false
    }

    /// 필터 준비에 쓸 숨겨진 패널의 식별자다. 패널 교체 시 이전 필터와 구별한다.
    static var preparedWindowIDs: Set<CGWindowID> {
        Set(preparedPanels.values.map { CGWindowID($0.windowNumber) })
    }

    /// 숨겨진 빈 창만 미리 만든다. 화면 이미지와 선택 상태는 캡처할 때마다 새로 준비한다.
    static func prepare() {
        let screens = NSScreen.screens
        let displayIDs = Set(screens.compactMap(\.displayID))
        preparedPanels = preparedPanels.filter { displayIDs.contains($0.key) }
        for screen in screens {
            guard let id = screen.displayID else { continue }
            if preparedPanels[id]?.frame != screen.frame {
                preparedPanels[id] = OverlayPanel(frame: screen.frame)
            }
        }
    }

    /// 사용 중인 창은 캐시에서 꺼내 다른 선택 흐름과 공유하지 않는다.
    static func takePanel(for screen: NSScreen) -> OverlayPanel {
        if let id = screen.displayID, let panel = preparedPanels.removeValue(forKey: id), panel.frame == screen.frame {
            return panel
        }
        return OverlayPanel(frame: screen.frame)
    }

    /// 화면과 입력 상태를 제거한 빈 창만 재사용한다. 연결 해제·배치 변경된 화면의 창은 버린다.
    static func recycle(_ panel: OverlayPanel, for screen: NSScreen) {
        panel.orderOut(nil)
        panel.makeFirstResponder(nil)
        panel.contentView = nil
        panel.isOpaque = true
        panel.backgroundColor = .black
        guard let id = screen.displayID,
              let current = NSScreen.screens.first(where: { $0.displayID == id }),
              current.frame == panel.frame,
              preparedPanels[id] == nil else { return }
        preparedPanels[id] = panel
    }

    /// 현재 패널을 제외하는 필터가 준비됐을 때만 선택 화면부터 띄운다.
    func runImmediate(includeAppWindows: Bool, startedAt: ContinuousClock.Instant) async throws -> SelectionResult? {
        panels = screens.map(Self.takePanel)
        let ids = Set(panels.map { CGWindowID($0.windowNumber) })
        if let request = ScreenCapturer.preparedOverlayCapture(
            screens: screens, excludingWindowIDs: ids, includeAppWindows: includeAppWindows
        ) {
            return try await run(startedAt: startedAt, capture: { try await ScreenCapturer.capture(request) })
        }
        // 제외할 패널을 확인하지 못한 첫 요청은 기존 방식으로 처리하고 다음 요청을 준비한다.
        recyclePanels()
        ScreenCapturer.prepare(excludingWindowIDs: Self.preparedWindowIDs)
        shots = try await ScreenCapturer.capture(screens: screens, includeAppWindows: includeAppWindows)
        return try await run(startedAt: startedAt)
    }

    /// UI를 표시한 뒤 캡처를 시작한다. 취소는 시스템의 이미지 응답을 기다리지 않는다.
    func run(
        startedAt: ContinuousClock.Instant,
        capture: (@MainActor () async throws -> [ScreenShot])? = nil
    ) async throws -> SelectionResult? {
        guard !screens.isEmpty else { throw CaptureError.noDisplay }
        defer { if !panels.isEmpty { recyclePanels() } }
        pending = nil
        reportedFirstDraw = false
        if capture != nil { shots.removeAll() }
        let picked = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let token = UUID()
                session = token
                screenObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.finish(nil) }
                }
                present(startedAt: startedAt, awaitingImage: capture != nil)
                Log.capture.info("오버레이 표시 요청까지 \((ContinuousClock.now - startedAt).milliseconds, format: .fixed(precision: 1))ms, 즉시 선택 \(capture != nil)")
                if let capture {
                    captureTask = Task { [weak self] in
                        do {
                            let shots = try await capture()
                            try Task.checkCancellation()
                            self?.receive(shots, session: token, startedAt: startedAt)
                        } catch {
                            guard self?.session == token else { return }
                            self?.finish(nil, error: error is CancellationError ? nil : error)
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(nil) }
        }
        return picked.map { SelectionResult(shot: shots[$0.index], pick: $0.pick) }
    }

    /// 동일 세션의 모든 화면 이미지가 도착했을 때만 연결하고 보관한 선택을 처리한다.
    private func receive(_ shots: [ScreenShot], session token: UUID, startedAt: ContinuousClock.Instant) {
        guard session == token, continuation != nil else { return }
        guard shots.count == screens.count,
              zip(shots, screens).allSatisfy({ $0.screen.displayID == $1.displayID }) else {
            finish(nil, error: CaptureError.noDisplay)
            return
        }
        self.shots = shots
        for (view, shot) in zip(views, shots) { view.attach(shot) }
        Log.capture.info("선택 이미지 준비까지 \((ContinuousClock.now - startedAt).milliseconds, format: .fixed(precision: 1))ms")
        completePendingSelection()
    }

    /// 먼저 끝낸 선택은 하나만 보관하고, 이미지가 없으면 취소 이외의 입력을 막는다.
    private func commit(index: Int, intent: SelectionIntent) {
        guard continuation != nil, pending == nil else { return }
        pending = (index, intent)
        views.forEach { $0.lockSelection() }
        completePendingSelection()
    }

    /// 논리 좌표를 실제 이미지 픽셀로 변환한 뒤 기존 선택 결과 계약으로 돌려준다.
    private func completePendingSelection() {
        guard let pending, shots.count == screens.count else { return }
        guard let pick = pending.intent.resolve(in: shots[pending.index]) else {
            self.pending = nil
            views.forEach { $0.resumeInteraction() }
            return
        }
        finish((pending.index, pick))
    }

    /// 모든 화면의 UI를 함께 표시하고, 이미지 준비 중에는 원래 앱을 비활성화하지 않는다.
    private func present(startedAt: ContinuousClock.Instant, awaitingImage: Bool) {
        if panels.isEmpty { panels = screens.map(Self.takePanel) }
        for (index, screen) in screens.enumerated() {
            let panel = panels[index]
            panel.isOpaque = !awaitingImage
            panel.backgroundColor = awaitingImage ? .clear : .black
            let view = SelectionView(
                screen: screen, frame: NSRect(origin: .zero, size: screen.frame.size),
                windows: localWindows(on: screen), pickingColor: pickingColor
            )
            if !awaitingImage { view.attach(shots[index]) }
            view.onFinish = { [weak self] intent in
                self?.commit(index: index, intent: intent)
            }
            view.onFirstDraw = { [weak self] in
                guard let self, !reportedFirstDraw else { return }
                reportedFirstDraw = true
                Log.capture.info("선택 화면 첫 그리기까지 \((ContinuousClock.now - startedAt).milliseconds, format: .fixed(precision: 1))ms (화면 출력 시점 아님)")
            }
            view.onCancel = { [weak self] in
                self?.finish(nil)
            }
            view.onPointerActivity = { [weak self, weak view] in
                self?.views.filter { $0 !== view }.forEach { $0.clearPointer() }
            }
            view.onDragStart = { [weak self, weak view] in
                // 다른 화면에서 진행 중이던 선택은 지운다
                self?.views.filter { $0 !== view }.forEach { $0.resetInteraction() }
            }
            panel.contentView = view
            view.prepareForPresentation()
            views.append(view)
        }

        // 모든 화면의 뷰를 준비한 뒤 함께 표시해 화면별로 뒤늦게 나타나는 현상을 줄인다.
        panels.forEach { $0.orderFrontRegardless() }
        if !awaitingImage { NSApp.activate() }
        let mouse = NSEvent.mouseLocation
        let keyPanel = panels.first { NSMouseInRect(mouse, $0.frame, false) } ?? panels.first
        keyPanel?.makeKey()
        if let keyPanel, let view = keyPanel.contentView {
            keyPanel.makeFirstResponder(view)
        }
        NSCursor.crosshair.set()
    }

    // 이 화면에 걸친 창을 화면 오버레이의 뷰 좌표(왼쪽 위 원점)로 바꾼다
    private func localWindows(on screen: NSScreen) -> [SelectionView.WindowRegion] {
        let frame = screen.frame
        return windows.filter { $0.frame.intersects(frame) }.map {
            SelectionView.WindowRegion(
                id: $0.id,
                rect: CGRect(x: $0.frame.minX - frame.minX, y: frame.maxY - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height)
            )
        }
    }

    /// 이미지가 없는 흐름에서도 모든 패널을 숨기고 재사용 가능한 상태로 돌린다.
    private func recyclePanels() {
        for (panel, screen) in zip(panels, screens) { Self.recycle(panel, for: screen) }
        panels.removeAll()
    }

    /// 완료·취소·오류 중 먼저 도착한 결과 하나만 처리하고 늦은 캡처 응답을 무시한다.
    private func finish(_ result: (index: Int, pick: SelectionPick)?, error: Error? = nil) {
        guard let continuation else { return }
        self.continuation = nil
        session = nil
        pending = nil
        captureTask?.cancel()
        captureTask = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        views.forEach { $0.finishPresentation() }
        recyclePanels()
        views.removeAll()
        NSCursor.arrow.set()
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume(returning: result) }
    }

}

/// 메뉴바·Dock 위까지 덮는 테두리 없는 창
final class OverlayPanel: NSPanel {
    init(frame: NSRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        isFloatingPanel = true
        level = .screenSaver
        setFrame(frame, display: false)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
