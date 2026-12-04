import AppKit
import Testing
@testable import mCapture

@Suite(.serialized)
@MainActor
struct SelectionViewTests {
    private func fixture() throws -> (OverlayPanel, SelectionView) {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first)
        let context = try #require(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8,
                                            bytesPerRow: 400, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let panel = OverlayPanel(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let view = SelectionView(shot: ScreenShot(screen: screen, image: image),
                                 frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        panel.contentView = view
        return (panel, view)
    }

    private func move(_ view: SelectionView, in panel: NSWindow) throws {
        let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: CGPoint(x: 20.5, y: 30.5),
                                                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: panel.windowNumber, context: nil,
                                                    eventNumber: 1, clickCount: 0, pressure: 0))
        view.mouseMoved(with: event)
    }

    private func lines(_ view: SelectionView) -> [CALayer] {
        view.subviews.last?.layer?.sublayers ?? []
    }

    @Test func crossingPanelsWithoutExitClearsPreviousCrosshair() throws {
        let (firstPanel, first) = try fixture()
        let (secondPanel, second) = try fixture()
        // Same ownership callbacks installed by the overlay controller, with no mouseExited.
        first.onPointerActivity = { second.clearPointer() }
        second.onPointerActivity = { first.clearPointer() }
        try move(first, in: firstPanel)
        #expect(lines(first).count == 4)
        #expect(lines(first).allSatisfy { !$0.isHidden })
        try move(second, in: secondPanel)
        #expect(lines(first).allSatisfy { $0.isHidden })
        #expect(lines(second).allSatisfy { !$0.isHidden })
        try move(first, in: firstPanel)
        #expect(lines(second).allSatisfy { $0.isHidden })
        #expect(lines(first).allSatisfy { !$0.isHidden })
        first.finishPresentation()
        #expect(lines(first).allSatisfy { $0.isHidden })
    }

    @Test func dragAndResetHideCrosshair() throws {
        let (panel, view) = try fixture()
        try move(view, in: panel)
        let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 40, y: 40),
                                                  modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: panel.windowNumber, context: nil,
                                                  eventNumber: 2, clickCount: 1, pressure: 1))
        view.mouseDown(with: down)
        #expect(lines(view).allSatisfy { $0.isHidden })
        view.resetInteraction()
        #expect(lines(view).allSatisfy { $0.isHidden })
        try move(view, in: panel)
        #expect(lines(view).allSatisfy { !$0.isHidden })
    }
    @Test func shiftSquareAndSpaceTranslationPreserveSelection() throws {
        let (panel, view) = try fixture()
        func event(_ type: NSEvent.EventType, _ point: CGPoint, shift: Bool = false) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point,
                                            modifierFlags: shift ? [.shift] : [],
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: panel.windowNumber, context: nil,
                                            eventNumber: 1, clickCount: 1, pressure: 1))
        }
        var picked: CGRect?
        view.onFinish = { if case .area(let rect) = $0 { picked = rect } }
        view.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 0, y: 100)))
        view.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: 75, y: 50), shift: true))
        view.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 75, y: 50), shift: true))
        let square = try #require(picked)
        #expect(square.width == square.height)
        #expect(square.width > 0)

        picked = nil
        view.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 0, y: 100)))
        view.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: 75, y: 50)))
        let space = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                 timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                                 characters: " ", charactersIgnoringModifiers: " ",
                                                 isARepeat: false, keyCode: 49))
        view.keyDown(with: space)
        view.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: 100, y: 25)))
        view.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 100, y: 25)))
        let moved = try #require(picked)
        #expect(moved.width == 75)
        #expect(moved.height == 50)
        #expect(moved.minX > 0)
        #expect(moved.minY > 0)
    }

    /// 드래그 도중 이미지가 연결되어도 논리 좌표의 앵커와 선택 크기는 유지된다.
    @Test func attachingImageDuringDragPreservesCoordinates() throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first)
        let panel = OverlayPanel(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let view = SelectionView(screen: screen, frame: panel.frame)
        panel.contentView = view
        let context = try #require(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8,
                                            bytesPerRow: 400, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let shot = ScreenShot(screen: screen, image: try #require(context.makeImage()))
        func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                            windowNumber: panel.windowNumber, context: nil,
                                            eventNumber: 1, clickCount: 1, pressure: 1))
        }
        var intent: SelectionIntent?
        view.onFinish = { intent = $0 }
        view.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 10, y: 90)))
        view.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: 30, y: 70)))
        view.attach(shot)
        view.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: 70, y: 50)))
        view.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 70, y: 50)))
        guard case .area(let rect) = intent else { Issue.record("영역 선택이 필요합니다"); return }
        #expect(rect == CGRect(x: 10, y: 10, width: 60, height: 40))
        guard case .area(let pixels) = intent?.resolve(in: shot) else { Issue.record("픽셀 영역이 필요합니다"); return }
        #expect(pixels.minX == (10 * shot.scale).rounded())
        #expect(pixels.maxX == (70 * shot.scale).rounded())
    }

}
