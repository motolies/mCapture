import AppKit
import MCaptureCore
import SwiftUI

/// 캡처 한 건을 편집하는 창
final class EditorWindowController: NSWindowController, NSWindowDelegate {
    var onClose: ((EditorWindowController) -> Void)?
    /// 캔버스에 이미지 파일을 끌어다 놓았을 때 (새 에디터로 연다)
    var onOpenFiles: (([URL]) -> Void)?
    /// 화면에 고정을 고르면 문서를 넘기고 에디터는 닫힌다
    var onPin: ((CaptureDocument, NSScreen?) -> Void)?

    private let canvas: CanvasView
    private let state: EditorState
    private static let toolbarHeight: CGFloat = 40

    /// others: 이미 열린 에디터 창. 같은 자리에 겹치지 않게 비켜 띄운다
    init(document: CaptureDocument, preferences: Preferences, exporter: Exporter, screen: NSScreen?, avoiding others: [NSWindow]) {
        state = EditorState(
            color: preferences.annotationColor,
            size: preferences.annotationSize,
            textFont: preferences.annotationTextFont,
            textBackground: preferences.annotationTextBackground,
            redactMode: preferences.annotationRedactMode
        )
        canvas = CanvasView(document: document, state: state, preferences: preferences, exporter: exporter)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 560, height: 320)

        let toolbar = NSHostingView(rootView: EditorToolbar(state: state))
        let root = NSView()
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        canvas.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(canvas)
        root.addSubview(toolbar)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: root.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: Self.toolbarHeight),
            canvas.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        window.contentView = root

        super.init(window: window)
        window.delegate = self
        canvas.onRequestClose = { [weak self] in self?.close() }
        canvas.onDocumentChange = { [weak self] in self?.updateTitle() }
        canvas.onOpenFiles = { [weak self] urls in self?.onOpenFiles?(urls) }
        canvas.onRequestPin = { [weak self] document in
            guard let self else { return }
            onPin?(document, self.window?.screen)
            close()
        }
        place(window, for: document, on: screen, avoiding: others)
        updateTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// 앱이 활성화되지 못해도 창이 보이도록 강제로 앞에 띄운다
    func present() {
        guard let window else { return }
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        window.makeFirstResponder(canvas)
    }

    /// 명령 팔레트와 제스처도 툴바와 동일한 편집 결과를 읽는다.
    func recognize(privacy: Bool) {
        canvas.recognizeOutput(privacy: privacy)
    }

    func windowWillClose(_ notification: Notification) {
        onClose?(self)
    }

    /// 다른 앱·창으로 가면 확대경·간격 표시를 지운다. 캔버스 추적 영역은 키 창에서만 동작해 mouseExited가 오지 않는다
    func windowDidResignKey(_ notification: Notification) {
        canvas.clearHover()
    }

    // 논리 크기 100%로 보이게 하되 화면의 90%를 넘지 않게 캡처한 화면 가운데에 둔다. 다른 에디터가 그 자리에 있으면 계단식으로 비킨다
    private func place(_ window: NSWindow, for document: CaptureDocument, on screen: NSScreen?, avoiding others: [NSWindow]) {
        guard let screen = screen ?? NSScreen.underMouse else { return }
        let area = screen.visibleFrame
        let logical = CGSize(width: document.visibleRect.width / document.scale, height: document.visibleRect.height / document.scale)
        let content = NSSize(
            width: min(max(logical.width + 48, window.minSize.width), area.width * 0.9),
            height: min(max(logical.height + 48 + Self.toolbarHeight, window.minSize.height), area.height * 0.9)
        )
        window.setContentSize(content)
        window.center(on: screen, avoiding: others)
    }

    private func updateTitle() {
        let rect = canvas.document.visibleRect
        window?.title = "\(AppVariant.current.displayName) — \(SizeLabel.text(pixelSize: rect.size, scale: canvas.document.scale))"
    }
}
