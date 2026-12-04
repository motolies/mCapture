import AppKit
import Testing
import MCaptureCore
@testable import mCapture

@Suite(.serialized)
@MainActor
struct SelectionOverlayControllerTests {
    /// 사용한 창을 돌려놓으면 이미지 뷰·입력 대상 없이 같은 빈 창을 다시 받는다.
    @Test func recycledPanelReleasesContentAndCanBeReused() throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first)
        SelectionOverlayController.prepare()
        let panel = SelectionOverlayController.takePanel(for: screen)
        #expect(!panel.isVisible)
        #expect(panel.frame == screen.frame)

        weak var releasedView: SelectionView?
        try autoreleasepool {
            let context = try #require(CGContext(
                data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            let image = try #require(context.makeImage())
            let view = SelectionView(
                shot: ScreenShot(screen: screen, image: image), frame: NSRect(origin: .zero, size: screen.frame.size)
            )
            releasedView = view
            panel.contentView = view
            panel.makeFirstResponder(view)
            SelectionOverlayController.recycle(panel, for: screen)
        }
        #expect(releasedView == nil)
        #expect(panel.contentView == nil)
        #expect(!panel.isVisible)

        let reused = SelectionOverlayController.takePanel(for: screen)
        #expect(reused === panel)
        SelectionOverlayController.recycle(reused, for: screen)
    }

    /// 캡처 중 화면 준비가 다시 실행되어도 사용 중인 창을 다른 흐름에 넘기지 않는다.
    @Test func preparingWhileCheckedOutDoesNotShareActivePanel() throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first)
        let active = SelectionOverlayController.takePanel(for: screen)
        SelectionOverlayController.prepare()
        SelectionOverlayController.recycle(active, for: screen)
        let prepared = SelectionOverlayController.takePanel(for: screen)
        #expect(prepared !== active)
        #expect(!prepared.isVisible)
        SelectionOverlayController.recycle(prepared, for: screen)
    }

    /// 화면 배치가 달라진 창은 캐시에 돌아가지 않고 현재 화면 크기로 다시 만든다.
    @Test func panelWithOutdatedFrameIsNotReused() throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first)
        let outdated = SelectionOverlayController.takePanel(for: screen)
        outdated.setFrame(screen.frame.insetBy(dx: 10, dy: 10), display: false)
        SelectionOverlayController.recycle(outdated, for: screen)

        let current = SelectionOverlayController.takePanel(for: screen)
        #expect(current !== outdated)
        #expect(current.frame == screen.frame)
        SelectionOverlayController.recycle(current, for: screen)
    }
    /// 시스템 캡처가 취소에 응답하지 않는 경우까지 재현할 수 있는 수동 완료 지점이다.
    @MainActor
    private final class CaptureGate {
        private var continuation: CheckedContinuation<Void, Never>?
        var waiting: Bool { continuation != nil }
        func wait() async { await withCheckedContinuation { continuation = $0 } }
        func release() {
            let saved = continuation
            continuation = nil
            saved?.resume()
        }
    }

    /// 캡처가 시작될 때까지 기다리되 테스트 실패가 무한 대기로 이어지지 않게 제한한다.
    private func waitForCapture(_ gate: CaptureGate) async throws {
        for _ in 0..<200 {
            if gate.waiting { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TestFailure.captureDidNotStart
    }

    /// 완료 콜백이 패널을 닫은 뒤 정리 코드가 실행되도록 기다린다.
    private func waitForClosure(_ panel: NSWindow) async throws {
        for _ in 0..<200 {
            if !panel.isVisible { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TestFailure.captureDidNotStart
    }

    private enum TestFailure: Error { case captureDidNotStart, captureFailed }

    /// 전체 화면과 같은 비율의 작은 단색 이미지로 결과 픽셀과 선택 UI를 분리해 검증한다.
    private func fixture() throws -> (NSScreen, ScreenShot, OverlayPanel) {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.underMouse)
        let width = 800
        let height = Int(CGFloat(width) * screen.frame.height / screen.frame.width)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let shot = ScreenShot(screen: screen, image: try #require(context.makeImage()))
        let panel = SelectionOverlayController.takePanel(for: screen)
        SelectionOverlayController.recycle(panel, for: screen)
        return (screen, shot, panel)
    }

    /// 실제 키 입력 처리 경로로 Tab·Esc를 전달한다.
    private func key(_ code: UInt16, in panel: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                     windowNumber: panel.windowNumber, context: nil, characters: "",
                                     charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
    }

    /// 이미지가 없는 상태에서도 드래그를 끝낼 수 있고 이미지가 온 뒤 한 번만 결과를 만든다.
    @Test func selectionCanFinishBeforeCapture() async throws {
        let (screen, shot, panel) = try fixture()
        let gate = CaptureGate()
        let overlay = SelectionOverlayController(screens: [screen])
        let interaction = Task { @MainActor in
            defer { gate.release(); (panel.contentView as? SelectionView)?.onCancel?() }
            try await waitForCapture(gate)
            let view = try #require(panel.contentView as? SelectionView)
            #expect(panel.isVisible && !panel.isOpaque)
            #expect(panel.firstResponder === view)
            #expect((view.subviews.first as? ImageLayerView)?.image == nil)
            @MainActor func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                windowNumber: panel.windowNumber, context: nil,
                                                eventNumber: 1, clickCount: 1, pressure: 1))
            }
            view.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 10, y: screen.frame.height - 20)))
            view.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: 210, y: screen.frame.height - 120)))
            view.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 210, y: screen.frame.height - 120)))
            #expect(panel.isVisible)
            view.onFinish?(.display)
            gate.release()
            try await waitForClosure(panel)
        }
        let result = try await overlay.run(startedAt: .now, capture: { await gate.wait(); return [shot] })
        try await interaction.value
        let rect = try #require(result?.rect)
        #expect(rect.minX == (10 * shot.scale).rounded())
        #expect(rect.maxX == (210 * shot.scale).rounded())
        #expect(rect.minY == (20 * shot.scale).rounded())
        #expect(rect.maxY == (120 * shot.scale).rounded())
        #expect(!panel.isVisible && panel.contentView == nil)
        #expect(panel.isOpaque)
    }

    /// 취소는 이미지 응답을 기다리지 않으며 이전 요청의 늦은 결과가 다음 선택을 닫지 않는다.
    @Test(arguments: [false, true])
    func cancellationAndLateResultDoNotAffectNextSession(rightClick: Bool) async throws {
        let (screen, shot, panel) = try fixture()
        let firstGate = CaptureGate()
        let first = SelectionOverlayController(screens: [screen])
        let cancel = Task { @MainActor in
            try await waitForCapture(firstGate)
            let view = try #require(panel.contentView as? SelectionView)
            view.onFinish?(.display)
            if rightClick {
                let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero,
                    modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1))
                view.rightMouseDown(with: event)
            } else {
                view.keyDown(with: try key(53, in: panel))
            }
        }
        let firstResult = try await first.run(startedAt: .now, capture: { await firstGate.wait(); return [shot] })
        try await cancel.value
        #expect(firstResult == nil)
        #expect(firstGate.waiting)
        #expect(!panel.isVisible)

        let nextGate = CaptureGate()
        let next = SelectionOverlayController(screens: [screen])
        let select = Task { @MainActor in
            defer { firstGate.release(); nextGate.release(); (panel.contentView as? SelectionView)?.onCancel?() }
            try await waitForCapture(nextGate)
            let view = try #require(panel.contentView as? SelectionView)
            firstGate.release()
            try await Task.sleep(for: .milliseconds(10))
            #expect(panel.isVisible && panel.contentView === view)
            view.onFinish?(.display)
            nextGate.release()
            try await waitForClosure(panel)
        }
        let result = try await next.run(startedAt: .now, capture: { await nextGate.wait(); return [shot] })
        try await select.value
        #expect(result?.shot.image === shot.image)
    }

    /// 이미지가 오기 전 Tab 요청도 픽셀을 읽을 수 있을 때 정확히 처리한다.
    @Test func tabBeforeCaptureResolvesColor() async throws {
        let (screen, shot, panel) = try fixture()
        let gate = CaptureGate()
        let overlay = SelectionOverlayController(screens: [screen])
        let tab = Task { @MainActor in
            defer { gate.release(); (panel.contentView as? SelectionView)?.onCancel?() }
            try await waitForCapture(gate)
            let view = try #require(panel.contentView as? SelectionView)
            view.keyDown(with: try key(48, in: panel))
            #expect(panel.isVisible)
            gate.release()
            try await waitForClosure(panel)
        }
        let result = try await overlay.run(startedAt: .now, capture: { await gate.wait(); return [shot] })
        try await tab.value
        guard case .color(let color, let asRGB) = result?.pick else { Issue.record("색상 결과가 필요합니다"); return }
        #expect(color.hex == "#FF0000")
        #expect(!asRGB)
    }

    /// 화면 구성이 바뀌면 이전 좌표와 이미지로 선택을 끝내지 않는다.
    @Test func screenChangeCancelsPendingSelection() async throws {
        let (screen, shot, panel) = try fixture()
        let gate = CaptureGate()
        let change = Task { @MainActor in
            try await waitForCapture(gate)
            (panel.contentView as? SelectionView)?.onFinish?(.display)
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        let result = try await SelectionOverlayController(screens: [screen]).run(
            startedAt: .now, capture: { await gate.wait(); return [shot] }
        )
        try await change.value
        #expect(result == nil && !panel.isVisible)
        #expect(gate.waiting)
        gate.release()
    }

    /// 외부 작업 취소도 시스템 캡처가 끝나기 전에 선택 창을 닫는다.
    @Test func taskCancellationClosesOverlayImmediately() async throws {
        let (screen, shot, panel) = try fixture()
        let gate = CaptureGate()
        let task = Task { @MainActor in
            let result = try await SelectionOverlayController(screens: [screen]).run(
                startedAt: .now, capture: { await gate.wait(); return [shot] }
            )
            #expect(result == nil)
        }
        try await waitForCapture(gate)
        task.cancel()
        try await task.value
        #expect(!panel.isVisible && gate.waiting)
        gate.release()
    }

    /// 최종 캡처 오류는 전달하고 패널·이미지·입력 상태를 정리한다.
    @Test func captureFailureClosesOverlay() async throws {
        let (screen, _, panel) = try fixture()
        do {
            _ = try await SelectionOverlayController(screens: [screen]).run(startedAt: .now, capture: {
                #expect(panel.isVisible)
                throw TestFailure.captureFailed
            })
            Issue.record("캡처 오류가 전달되어야 합니다")
        } catch TestFailure.captureFailed {
            #expect(!panel.isVisible && panel.contentView == nil)
        }
    }

    /// 기존 창·색 모드는 준비된 이미지로 시작하고 기존 결과 형식을 유지한다.
    @Test(arguments: [false, true])
    func preparedWindowAndColorModesStillResolve(pickingColor: Bool) async throws {
        let (screen, shot, panel) = try fixture()
        let click = Task { @MainActor in
            defer { (panel.contentView as? SelectionView)?.onCancel?() }
            for _ in 0..<200 {
                if let view = panel.contentView as? SelectionView, panel.isVisible {
                    #expect(panel.isOpaque)
                    #expect((view.subviews.first as? ImageLayerView)?.image === shot.image)
                    let location = CGPoint(x: screen.frame.width / 2, y: screen.frame.height / 2)
                    let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: location,
                        modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                        eventNumber: 1, clickCount: 1, pressure: 1))
                    view.mouseDown(with: down)
                    if !pickingColor {
                        let up = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: location,
                            modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                            eventNumber: 2, clickCount: 1, pressure: 0))
                        view.mouseUp(with: up)
                    }
                    return
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw TestFailure.captureDidNotStart
        }
        let overlay = SelectionOverlayController(
            shots: [shot], windows: [WindowTarget(id: 91, frame: screen.frame, ownerName: "test")], pickingColor: pickingColor
        )
        let result = try await overlay.run(startedAt: .now)
        try await click.value
        if pickingColor {
            guard case .color(let color, _) = result?.pick else { Issue.record("색상 결과가 필요합니다"); return }
            #expect(color.hex == "#FF0000")
        } else {
            guard case .window(let id) = result?.pick else { Issue.record("창 결과가 필요합니다"); return }
            #expect(id == 91)
        }
    }

    /// 배율이 다른 디스플레이에서도 최종 영역에 실제 이미지 배율을 정확히 한 번 적용한다.
    @Test(arguments: [1, 2])
    func selectionUsesCapturedPixelScale(scale: Int) throws {
        let (screen, _, _) = try fixture()
        let width = Int(screen.frame.width) * scale
        let context = try #require(CGContext(data: nil, width: width, height: 200, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let shot = ScreenShot(screen: screen, image: try #require(context.makeImage()))
        let intent = SelectionIntent.area(CGRect(x: 10, y: 20, width: 50, height: 40))
        guard case .area(let rect) = intent.resolve(in: shot) else { Issue.record("영역 결과가 필요합니다"); return }
        #expect(rect == CGRect(x: 10 * scale, y: 20 * scale, width: 50 * scale, height: 40 * scale))
    }

}
