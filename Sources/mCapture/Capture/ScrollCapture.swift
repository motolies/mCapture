import AppKit
@preconcurrency import ScreenCaptureKit
import MCaptureCore

/// 원래 앱이 스크롤 입력을 계속 받는 동안 미리보기와 제어 버튼만 위에 띄운다.
@MainActor
final class ScrollCapture {
    private let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 302, height: 158),
                                styleMask: [.nonactivatingPanel, .titled], backing: .buffered, defer: false)
    private let preview = NSImageView()
    private let height = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private lazy var retry = NSButton(title: "재시도", target: self, action: #selector(resume))
    private var paused = false
    private var finished = false
    private var cancelled = false

    /// 선택 영역 반대쪽에 배치하고, 필요하면 사용자가 다른 위치로 옮길 수 있게 한다.
    private func present(screen: NSScreen, rect: CGRect, scale: CGFloat) {
        panel.title = "스크롤 캡처"
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        let bounds = screen.visibleFrame
        let x = rect.midX / scale > screen.frame.width / 2 ? bounds.minX + 12 : bounds.maxX - panel.frame.width - 12
        panel.setFrameOrigin(CGPoint(x: x, y: bounds.maxY - panel.frame.height - 12))
        preview.frame = CGRect(x: 10, y: 10, width: 72, height: 138)
        preview.imageScaling = .scaleProportionallyUpOrDown
        height.frame = CGRect(x: 91, y: 120, width: 202, height: 24)
        height.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        message.frame = CGRect(x: 91, y: 48, width: 198, height: 67)
        let finish = NSButton(title: "완료", target: self, action: #selector(finish))
        let cancel = NSButton(title: "취소", target: self, action: #selector(cancel))
        for (i, button) in [retry, cancel, finish].enumerated() {
            button.frame = CGRect(x: 84 + i * 70, y: 10, width: 76, height: 32)
            panel.contentView?.addSubview(button)
        }
        panel.contentView?.addSubview(preview)
        panel.contentView?.addSubview(height)
        panel.contentView?.addSubview(message)
        resume()
        panel.orderFrontRegardless()
    }

    @objc private func finish() { finished = true }

    /// 대상 화면이 바뀌면 그때까지 이어붙인 결과로 끝낸다.
    func finishEarly() { finished = true }

    @objc private func cancel() { cancelled = true }

    @objc private func resume() {
        paused = false
        retry.isEnabled = false
        message.stringValue = "조금씩 아래로 스크롤한 뒤 멈추세요. 미리보기를 확인하고 완료를 누르세요."
    }

    private func update(_ image: CGImage) {
        preview.image = NSImage(cgImage: image, size: .zero)
        height.stringValue = "\(image.width) × \(image.height) px"
    }

    /// 최초 선택과 같은 앱 창 설정을 유지하되 진행 패널은 항상 제외한다.
    private func frameFilter(screen: NSScreen, includeAppWindows: Bool) async throws -> SCContentFilter {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else {
            throw CaptureError.noDisplay
        }
        if includeAppWindows {
            guard let control = content.windows.first(where: { $0.windowID == CGWindowID(panel.windowNumber) }) else {
                throw CaptureError.overlayFilterUnavailable
            }
            return SCContentFilter(display: display, excludingWindows: [control])
        }
        let apps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        guard !apps.isEmpty else { throw CaptureError.overlayFilterUnavailable }
        return SCContentFilter(display: display, excludingApplications: apps, exceptingWindows: [])
    }

    /// 선택한 영역만 다시 읽고 두 번 연속 같은 화면이 관측된 경우만 결합한다.
    /// 도중에 화면을 읽지 못하면 이미 이어붙인 결과를 버리지 않고 돌려준다.
    func run(_ selection: SelectionResult, includeAppWindows: Bool) async throws -> CGImage? {
        let shot = selection.shot
        guard let rect = selection.rect, var output = shot.image.cropping(to: rect),
              let stitcher = ScrollStitcher(first: SendableImage(output)) else {
            ToastPanel.show("더 작은 영역을 드래그해 주세요", systemImage: "rectangle.dashed")
            return nil
        }
        present(screen: shot.screen, rect: rect, scale: shot.scale)
        defer { panel.orderOut(nil) }
        update(output)
        let firstHeight = output.height
        let filter = try await frameFilter(screen: shot.screen, includeAppWindows: includeAppWindows)
        let config = SCStreamConfiguration()
        config.sourceRect = rect.applying(CGAffineTransform(scaleX: 1 / shot.scale, y: 1 / shot.scale))
        config.width = output.width
        config.height = output.height
        config.showsCursor = false
        config.captureResolution = .best
        var last: ScrollRows?
        while !finished && !cancelled {
            try await Task.sleep(for: .milliseconds(350))
            guard !paused && !finished && !cancelled else { continue }
            let part: CGImage
            do {
                part = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            } catch {
                guard !(error is CancellationError), finished || output.height > firstHeight else { throw error }
                Log.capture.error("스크롤 캡처 중단, 이어붙인 결과로 마침: \(error.localizedDescription, privacy: .public)")
                break
            }
            try Task.checkCancellation()
            let frame = SendableImage(part)
            let rows = await Task.detached(priority: .utility) { ScrollRows(frame.cgImage) }.value
            guard let rows else { throw CaptureError.noDisplay }
            guard !finished && !cancelled else { break }
            defer { last = rows }
            guard let last, rows.stable(comparedWith: last) else { continue }
            switch await stitcher.append(frame, rows: rows) {
            case .same: break
            case .joined(let result):
                output = result.cgImage
                update(output)
            case .retry:
                paused = true
                retry.isEnabled = true
                message.stringValue = "겹치는 부분을 찾지 못했습니다. 마지막 위치로 조금 올린 뒤 재시도하세요."
            case .limit:
                paused = true
                message.stringValue = "이미지 크기 또는 메모리 한도에 도달했습니다. 완료를 눌러 결과를 확인하세요."
            }
        }
        try Task.checkCancellation()
        return cancelled ? nil : output
    }
}
