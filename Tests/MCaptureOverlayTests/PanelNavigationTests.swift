import AppKit
import Testing
import MCaptureCore
@testable import mCapture

@Suite(.serialized)
@MainActor
struct PanelNavigationTests {
    /// 합성 키는 해당 테스트 창에만 전달한다.
    private func key(_ code: UInt16, _ text: String, in window: NSWindow) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        window.sendEvent(event)
    }

    @Test func arrowNavigation() throws {
        _ = NSApplication.shared
        let panel = PalettePanel(contentRect: .zero, styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        let model = PaletteSelection(actions: [.captureArea, .captureWindow, .recapture])
        panel.selection = model
        try key(125, "\u{F701}", in: panel)
        #expect(model.selection == 1)
        try key(126, "\u{F700}", in: panel)
        #expect(model.selection == 0)
        model.query = "ㅊㅋㅊ"
        #expect(model.matches == [.captureWindow])
        try key(125, "\u{F701}", in: panel)
        #expect(model.selection == 0)
    }

    #if DEBUG
    @Test func quickLookKeepsSelection() throws {
        _ = NSApplication.shared
        let finder = FindFilePanel()
        defer { finder.orderOut(nil) }
        let url = URL(fileURLWithPath: #filePath)
        let hit = SearchHit(id: 1, name: url.lastPathComponent, path: url.path, flags: [])
        finder.present(on: nil, activate: false)
        finder.setQuery("Panel")
        finder.show([hit])
        try key(49, " ", in: finder)
        #expect(finder.query == "Panel ")
        #expect(finder.childWindows?.contains { $0 is FilePreview } != true)
        finder.setQuery("Panel")
        finder.show([hit])
        let hasPreview = { finder.childWindows?.contains { $0 is FilePreview } == true }
        finder.debugKey(command: nil, text: nil, keyCode: 16, modifiers: "cmd")
        #expect(hasPreview())
        try key(53, "\u{1b}", in: finder)
        #expect(!hasPreview())
        finder.debugKey(command: "moveDown:", text: nil, keyCode: nil, modifiers: nil)
        try key(49, " ", in: finder)
        #expect(hasPreview())
        try key(49, " ", in: finder)
        #expect(!hasPreview())
        #expect(finder.query == "Panel")
        #expect(finder.selectedHit == hit)
    }
    #endif
}
