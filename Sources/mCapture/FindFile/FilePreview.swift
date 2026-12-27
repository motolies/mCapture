import AppKit
import QuickLookUI

/// 검색 필드의 키 포커스와 선택 범위를 그대로 둔 채 자식 패널에서 Quick Look을 실행한다.
final class FilePreview: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init?(url: URL, owner: NSWindow) {
        let area = owner.screen?.visibleFrame ?? owner.frame
        let frame = NSRect(x: 0, y: 0, width: min(820, area.width * 0.8), height: min(640, area.height * 0.8))
        guard let view = QLPreviewView(frame: frame, style: .normal) else { return nil }
        super.init(contentRect: frame, styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = url.lastPathComponent
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = owner.level
        contentView = view
        view.shouldCloseWithWindow = true
        view.autostarts = false
        view.previewItem = url as NSURL
        setFrameOrigin(NSPoint(x: area.midX - self.frame.width / 2, y: area.midY - self.frame.height / 2))
        owner.addChildWindow(self, ordered: .above)
    }

    override func close() {
        parent?.removeChildWindow(self)
        super.close()
    }
}
