import AppKit
import AVKit
import ImageIO
import MCaptureCore

/// 녹화를 마친 뒤 결과를 확인하는 창. MP4는 재생·자르기, GIF는 움직이는 미리보기만 제공한다
final class RecordingPreviewController: NSWindowController, NSWindowDelegate {
    var onClose: ((RecordingPreviewController) -> Void)?
    /// 창이 보여 주는 파일. 자르면 새 파일로 바뀌고, 버튼도 새 파일에 적용된다
    private(set) var url: URL
    private var playerView: AVPlayerView?
    private var exportTask: Task<Void, Never>?
    private let trimButton = NSButton(title: "자르기…", target: nil, action: nil)
    private let trashButton = NSButton(title: "휴지통으로 이동", target: nil, action: nil)

    /// 영상이나 GIF의 픽셀 크기. 읽지 못하면 기본 크기를 쓴다
    static func pixelSize(of url: URL) async -> CGSize {
        let fallback = CGSize(width: 1280, height: 720)
        if url.pathExtension == "gif" {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Double,
                  let height = properties[kCGImagePropertyPixelHeight] as? Double else { return fallback }
            return CGSize(width: width, height: height)
        }
        let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first
        return (try? await track?.load(.naturalSize)) ?? fallback
    }

    init(url: URL, pixelSize: CGSize, screen: NSScreen?, avoiding others: [NSWindow]) {
        self.url = url
        let area = (screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        let points = CGSize(width: pixelSize.width / (screen?.backingScaleFactor ?? 2), height: pixelSize.height / (screen?.backingScaleFactor ?? 2))
        let fit = min(1, area.width * 0.7 / max(points.width, 1), area.height * 0.7 / max(points.height, 1))
        let barHeight: CGFloat = 48
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: max(520, points.width * fit), height: max(300, points.height * fit) + barHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentMinSize = CGSize(width: 520, height: 300)
        super.init(window: window)
        window.delegate = self

        let content = NSView(frame: window.contentLayoutRect)
        let media = makeMediaView()
        media.frame = CGRect(x: 0, y: barHeight, width: content.bounds.width, height: content.bounds.height - barHeight)
        media.autoresizingMask = [.width, .height]
        content.addSubview(media)
        let copy = NSButton(title: "파일 복사", target: self, action: #selector(copy(_:)))
        let reveal = NSButton(title: "Finder에서 보기", target: self, action: #selector(reveal))
        trimButton.target = self
        trimButton.action = #selector(trim)
        trashButton.target = self
        trashButton.action = #selector(moveToTrash)
        let buttons = NSStackView(views: (playerView == nil ? [] : [trimButton]) + [copy, reveal, trashButton])
        buttons.frame = CGRect(x: 12, y: 8, width: content.bounds.width - 24, height: 32)
        buttons.autoresizingMask = [.width]
        content.addSubview(buttons)
        window.contentView = content
        load(url)
        window.center(on: screen, avoiding: others)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func makeMediaView() -> NSView {
        guard url.pathExtension != "gif" else {
            let view = NSImageView()
            view.imageScaling = .scaleProportionallyDown
            view.animates = true
            view.image = NSImage(contentsOf: url)
            // 원본 크기가 창 크기를 밀어내지 않게 한다
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            return view
        }
        let view = AVPlayerView()
        // 자르기 화면은 inline·floating 조작 방식에서만 열린다
        view.controlsStyle = .inline
        playerView = view
        return view
    }

    private func load(_ url: URL) {
        self.url = url
        window?.title = url.lastPathComponent
        if let playerView { playerView.player = AVPlayer(url: url) }
    }

    /// 앱이 활성화되지 못해도 창이 보이도록 강제로 앞에 띄운다.
    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }

    /// 재생기의 자르기 화면에서 확정하면 고른 구간을 새 파일로 내보낸다.
    @objc private func trim() {
        guard exportTask == nil, let playerView, playerView.canBeginTrimming else { return }
        playerView.beginTrimming { [weak self] result in
            MainActor.assumeIsolated {
                guard result == .okButton else { return }
                self?.exportSelection()
            }
        }
    }

    private func exportSelection() {
        guard let item = playerView?.player?.currentItem else { return }
        guard let range = RecordingTrim.range(start: item.reversePlaybackEndTime, end: item.forwardPlaybackEndTime, duration: item.duration) else {
            ToastPanel.show("잘라 낼 구간이 없습니다", systemImage: "scissors", on: window?.screen)
            return
        }
        playerView?.player?.pause()
        setExporting(true)
        let source = url
        exportTask = Task {
            do {
                let result = try await RecordingTrim.export(source, range: range)
                load(result)
                ToastPanel.show("자른 영상 저장됨 · \(result.lastPathComponent)", on: window?.screen)
            } catch {
                Log.capture.error("영상 자르기 실패: \(error.localizedDescription, privacy: .public)")
                item.reversePlaybackEndTime = .invalid
                item.forwardPlaybackEndTime = .invalid
                ToastPanel.show("영상을 자르지 못했습니다: \(error.localizedDescription)", systemImage: "xmark.octagon.fill", on: window?.screen)
            }
            exportTask = nil
            setExporting(false)
        }
    }

    private func setExporting(_ exporting: Bool) {
        trimButton.isEnabled = !exporting
        trashButton.isEnabled = !exporting
    }

    /// 앱을 끝내기 전에 내보내던 파일을 마저 확정한다.
    func waitForExport() async { await exportTask?.value }

    @objc func copy(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        let copied = NSPasteboard.general.writeObjects([url as NSURL])
        ToastPanel.show(copied ? "파일 복사됨 · \(url.lastPathComponent)" : "파일을 복사하지 못했습니다",
                        systemImage: copied ? "checkmark.circle.fill" : "xmark.octagon.fill", on: window?.screen)
    }

    @objc private func reveal() { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    /// 옮기지 못하면 창을 남겨 다시 시도할 수 있게 한다.
    @objc private func moveToTrash() {
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            close()
        } catch {
            ToastPanel.show("휴지통으로 옮기지 못했습니다: \(error.localizedDescription)", systemImage: "xmark.octagon.fill", on: window?.screen)
        }
    }

    /// 자른 파일을 쓰는 동안에는 결과를 알릴 수 있게 창을 열어 둔다.
    func windowShouldClose(_ sender: NSWindow) -> Bool { exportTask == nil }

    func windowWillClose(_ notification: Notification) {
        playerView?.player?.pause()
        playerView?.player = nil
        onClose?(self)
    }
}
