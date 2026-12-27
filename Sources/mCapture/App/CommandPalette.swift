import AppKit
import SwiftUI
import MCaptureCore

extension AppAction {
    /// 동작 ID도 영문 검색어로 쓴다. 사용자가 흔히 찾는 다른 이름을 더한다.
    func matches(_ query: String) -> Bool {
        let extra: String = switch self {
        case .captureHistory: "history search ocr 검색"
        case .recognizeText, .editorOCR: "ocr qr"
        case .privacyMasks: "redact mask privacy"
        case .pickColor: "color picker"
        case .findFile: "file search"
        case .sleep30, .sleep60, .sleep120, .sleepAlways, .sleepUntil, .sleepOff, .toggleSleepPrevention: "awake caffeine"
        case .recordArea: "screen recording video mp4 region 화면 녹화"
        case .recordScreen: "full screen recording video mp4"
        case .gifArea: "screen recording video region 화면 녹화"
        case .gifScreen: "full screen recording video"
        case .captureArea: "screenshot region"
        case .captureWindow: "screenshot"
        case .captureFullscreen: "screenshot full screen"
        case .recapture: "repeat capture last area screenshot"
        case .scrollCapture: "scrolling screenshot"
        case .delay3, .delay5, .delay10: "delay capture"
        case .leftHalf, .rightHalf, .topHalf, .bottomHalf, .topLeft, .topRight, .bottomLeft, .bottomRight, .nextDisplay: "window 창 분할"
        case .stitchImages: "merge join"
        case .compareImages: "diff"
        default: ""
        }
        let name = title.replacingOccurrences(of: " ", with: "")
        let terms = "\(name) \(HangulText.choseong(of: name)) \(rawValue) \(extra)".lowercased()
        return HangulText.nfc(query).lowercased().split(whereSeparator: \.isWhitespace).allSatisfy { terms.contains($0) }
    }
}

/// 다른 앱의 포커스 창을 그대로 대상으로 삼을 수 있도록 앱을 활성화하지 않는다.
@MainActor
final class CommandPalette: NSObject, NSWindowDelegate {
    private let panel = PalettePanel(contentRect: .zero, styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView],
                                backing: .buffered, defer: false)

    func show(actions: [AppAction], perform: @escaping (AppAction) -> Void) {
        guard !panel.isVisible else { panel.orderOut(nil); return }
        panel.delegate = self
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let model = PaletteSelection(actions: actions)
        panel.selection = model
        panel.contentViewController = NSHostingController(rootView: PaletteView(model: model) { [weak self] action in
            self?.panel.orderOut(nil)
            if let action { perform(action) }
        })
        panel.setContentSize(NSSize(width: 490, height: 394))
        if let area = NSScreen.underMouse?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: area.midX - 245, y: area.midY - 197))
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        panel.orderOut(nil)
    }
}

/// 검색 필드가 방향키를 커서 이동으로 소비하기 전에 목록 이동을 처리한다.
final class PalettePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var selection: PaletteSelection?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let selection,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           (firstResponder as? NSTextView)?.hasMarkedText() != true {
            switch event.keyCode {
            case 125, 126: selection.move(event.keyCode == 125 ? 1 : -1); return
            case 53: orderOut(nil); return
            default: break
            }
        }
        super.sendEvent(event)
    }
}

@MainActor
final class PaletteSelection: ObservableObject {
    let actions: [AppAction]
    @Published var query = "" {
        didSet { selection = 0 }
    }
    @Published private(set) var selection = 0
    var matches: [AppAction] { actions.filter { $0.matches(query) } }

    init(actions: [AppAction]) { self.actions = actions }

    func move(_ delta: Int) {
        selection = max(0, min(selection + delta, matches.count - 1))
    }
}

private struct PaletteView: View {
    @ObservedObject var model: PaletteSelection
    let finish: (AppAction?) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        let matches = model.matches
        let selection = model.selection
        VStack(spacing: 8) {
            TextField("명령 검색 · 한글, 초성, English", text: $model.query)
                .font(.title3).textFieldStyle(.plain).padding(8)
                .focused($focused).onAppear { focused = true }
                .onSubmit { if matches.indices.contains(selection) { finish(matches[selection]) } }
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    if matches.isEmpty { Text("일치하는 명령이 없습니다").foregroundStyle(.secondary).padding() }
                    VStack(spacing: 2) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, action in
                            Button { finish(action) } label: {
                                HStack {
                                    Text(action.title)
                                    Spacer()
                                    if let slot = action.hotkeyAction {
                                        Text(Preferences.shared.hotkey(for: slot).displayString).foregroundStyle(.secondary)
                                    }
                                }.padding(8).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(index == selection ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 6))
                            .id(index)
                        }
                    }
                }
                .onChange(of: model.query) { reader.scrollTo(0) }
                .onChange(of: selection) { reader.scrollTo(selection) }
            }
            Divider()
            Text("↑ ↓ 선택    ↩ 실행    Esc 닫기").font(.caption).foregroundStyle(.secondary)
        }
        .padding(12).frame(width: 490, height: 394)
        .onExitCommand { finish(nil) }
    }
}
