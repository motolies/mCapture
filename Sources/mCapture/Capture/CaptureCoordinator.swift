import AppKit
import AVFoundation
import MCaptureCore

/// 녹화·스크롤 캡처가 읽고 있는 화면의 구성
struct CaptureDisplay: Equatable {
    let id: CGDirectDisplayID
    let frame: CGRect
    let scale: CGFloat

    /// 다른 화면이나 Dock만 바뀌고 이 화면의 위치·크기·배율은 그대로인지 판정한다.
    func remains(in displays: [CaptureDisplay]) -> Bool { displays.contains(self) }
}

extension CaptureDisplay {
    /// 디스플레이 번호를 알 수 없는 화면은 추적하지 않는다.
    @MainActor
    init?(_ screen: NSScreen) {
        guard let id = screen.displayID else { return nil }
        self.init(id: id, frame: screen.frame, scale: screen.backingScaleFactor)
    }
}

/// 캡처 → 선택 → 캡처 후 동작(복사·저장·에디터)까지의 흐름을 조정한다
@MainActor
final class CaptureCoordinator {
    private let preferences: Preferences
    private let exporter: Exporter
    private let ensurePermission: @MainActor () -> Bool
    /// 캡처 흐름이 진행 중인지. 이 동안 다른 캡처를 시작하지 않는다
    private(set) var isCapturing = false
    /// 제스처 서비스가 동작을 실행하지 않아야 하는지
    var blocksGestures: Bool {
        Self.blocksGestures(isCapturing: isCapturing, isRecording: recorder?.phase == .recording, isScrolling: scroller != nil)
    }
    var recordingStatus: ((RecordingStatus?) -> Void)?
    private var recorder: ScreenRecorder?
    private var recordingOverlay: RecordingOverlay?
    var hasRecording: Bool { recorder != nil }
    private var scroller: ScrollCapture?
    /// 진행 중인 녹화·스크롤 캡처의 대상 화면
    private var activeDisplay: CaptureDisplay?
    private var lastRegion: CaptureRegion?
    private var captureTask: Task<Void, Never>?
    private var editors: [EditorWindowController] = []
    private var pins: [PinPanel] = []
    private var recordingPreviews: [RecordingPreviewController] = []
    /// 종료를 기다리는 동안 저장된 녹화는 곧 닫힐 미리보기 창을 띄우지 않는다
    private var isQuitting = false
    /// 빈 캔버스는 하나만 띄운다. 다시 요청하면 그 창을 앞으로 가져온다
    private var blankCanvas: BlankCanvasWindowController?

    init(preferences: Preferences, exporter: Exporter,
         ensurePermission: @escaping @MainActor () -> Bool = ScreenRecordingPermission.ensureGranted) {
        self.ensurePermission = ensurePermission
        self.preferences = preferences
        self.exporter = exporter
    }

    /// 선택 화면부터 표시하고 백그라운드에서 준비한 이미지로 영역 캡처를 완성한다.
    func captureArea() {
        run {
            guard let result = try await self.select(opensEditor: self.preferences.afterCaptureOpenEditor, immediate: true) else { return }
            try await self.deliver(result)
        }
    }

    /// 선택 오버레이와 카운트다운에서만 제스처를 막고, 사용자가 다른 앱을 쓰는 녹화·스크롤 캡처 중에는 허용한다.
    static func blocksGestures(isCapturing: Bool, isRecording: Bool, isScrolling: Bool) -> Bool {
        isCapturing && !isRecording && !isScrolling
    }

    /// 디스플레이가 바뀌면 응답 대기 중인 재캡처도 무효로 한다.
    /// 녹화·스크롤 캡처는 대상 화면이 그대로면 계속하고, 바뀌었으면 그때까지의 결과를 남기고 끝낸다.
    func screenChanged() {
        lastRegion = nil
        recordingOverlay?.screensChanged()
        if let activeDisplay, activeDisplay.remains(in: NSScreen.screens.compactMap { CaptureDisplay($0) }) { return }
        if hasRecording { stopRecording() }
        else if let scroller { scroller.finishEarly() }
        else { captureTask?.cancel() }
    }

    /// 커서 위치와 무관하게 선택한 디스플레이 하나에서 새 픽셀을 가져온다.
    func recapture() {
        guard let region = lastRegion, let screen = NSScreen.screens.first(where: { $0.displayID == region.id }) else {
            ToastPanel.show("영역을 먼저 선택해 주세요", systemImage: "rectangle.dashed")
            return
        }
        run {
            let name = NSWorkspace.shared.frontmostApplication?.localizedName
            guard let shot = try await ScreenCapturer.capture(screens: [screen], includeAppWindows: self.preferences.includeAppWindows).first,
                  self.lastRegion == region,
                  region.matches(id: shot.screen.displayID, width: shot.image.width, height: shot.image.height, scale: shot.scale) else {
                self.lastRegion = nil
                ToastPanel.show("영역을 먼저 선택해 주세요", systemImage: "rectangle.dashed")
                return
            }
            try Task.checkCancellation()
            try await self.deliver(SelectionResult(shot: shot, pick: .area(region.rect), appName: name))
        }
    }

    /// 카운트다운 뒤 모든 화면을 먼저 멈춰 메뉴·도구 설명을 보존한다.
    func delayed(seconds: Int = 3) {
        run {
            try await self.countdown("영역 캡처", seconds: seconds, screen: .underMouse)
            guard let result = try await self.select(opensEditor: self.preferences.afterCaptureOpenEditor) else { return }
            try await self.deliver(result)
        }
    }

    private func countdown(_ title: String, seconds: Int, screen: NSScreen?) async throws {
        let countdown = CaptureCountdown()
        countdown.onCancel = { [weak self] in self?.captureTask?.cancel() }
        try await countdown.show(title: title, seconds: seconds, screen: screen)
    }

    /// 수동으로 스크롤하는 동안 원래 앱에 포커스를 두고 최종 결과만 편집기로 보낸다.
    func scrollCapture() {
        run {
            guard let selection = try await self.select(opensEditor: false) else { return }
            let scroller = ScrollCapture()
            self.scroller = scroller
            self.activeDisplay = CaptureDisplay(selection.shot.screen)
            defer {
                self.scroller = nil
                self.activeDisplay = nil
            }
            guard let image = try await scroller.run(selection, includeAppWindows: self.preferences.includeAppWindows) else { return }
            self.openEditor(CaptureDocument(image: image, scale: selection.shot.scale, sourceAppName: selection.appName),
                            screen: selection.shot.screen)
        }
    }

    /// 선택 직후 포커스를 복원하고, 화면 좌표는 픽셀에서 디스플레이의 로컬 포인트로 한 번만 변환한다.
    /// 이미 녹화 중이면 새로 시작하지 않고 중지한다. 메뉴·제스처·단축키가 같은 토글로 동작한다.
    func record(gif: Bool, fullscreen: Bool) {
        if hasRecording {
            stopRecording()
            return
        }
        let originalScreen = NSScreen.underMouse
        let appName = NSWorkspace.shared.frontmostApplication?.localizedName
        run {
            let screen: NSScreen
            var rect: CGRect?
            if fullscreen {
                guard let originalScreen else { throw CaptureError.noDisplay }
                screen = originalScreen
            } else {
                guard let selection = try await self.select(opensEditor: false) else { return }
                guard let pixels = selection.rect else {
                    ToastPanel.show("녹화할 영역을 드래그해 주세요", systemImage: "rectangle.dashed")
                    return
                }
                screen = selection.shot.screen
                let scale = selection.shot.scale
                rect = pixels.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
            }
            try Task.checkCancellation()
            let recorder = ScreenRecorder()
            self.recorder = recorder
            self.activeDisplay = CaptureDisplay(screen)
            let overlay = self.makeRecordingOverlay(screen: screen, rect: rect)
            let annotations = RecordingAnnotations(
                frame: overlay.recordedFrame, clicks: self.preferences.recordingClicks, keys: self.preferences.recordingKeys,
                includesOwnApp: self.preferences.includeAppWindows, ignoredWindowIDs: { overlay.windowIDs }
            )
            let update = { (status: RecordingStatus) in
                self.recordingStatus?(status)
                overlay.update(status)
                switch status {
                case .recording: annotations?.start()
                case .finishing: annotations?.close()
                case .preparing, .countdown: break
                }
            }
            update(.preparing)
            overlay.show()
            annotations?.show()
            defer {
                annotations?.close()
                overlay.close()
                self.recordingOverlay = nil
                self.recorder = nil
                self.activeDisplay = nil
                self.recordingStatus?(nil)
            }
            let microphone = !gif && self.preferences.recordingMicrophone ? await self.prepareMicrophone(on: screen) : false
            try await CaptureCountdown.wait(seconds: self.preferences.recordingCountdown) { update(.countdown($0)) }
            try Task.checkCancellation()
            update(.preparing)
            let url = try await recorder.record(screen: screen, rect: rect, gif: gif, preferences: self.preferences,
                                                appName: appName, hidden: overlay.windowIDs,
                                                shown: annotations?.windowIDs ?? [],
                                                microphone: microphone, status: update)
            ToastPanel.show(recorder.reachedLimit ? "GIF 최대 \(RecordingFormat.gifSeconds)초에 도달해 저장했습니다"
                            : "녹화 저장됨 · \(url.lastPathComponent)", on: screen)
            await self.finishRecording(url, screen: screen)
        }
    }

    /// 설정한 완료 후 동작을 실행한다. 종료 중이면 미리보기 대신 Finder로 저장 위치를 알린다.
    private func finishRecording(_ url: URL, screen: NSScreen) async {
        switch preferences.recordingCompletion {
        case .none: return
        case .preview where !isQuitting:
            showRecordingPreview(url, pixelSize: await RecordingPreviewController.pixelSize(of: url), screen: screen)
        case .preview, .finder: NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// 녹화마다 새 창을 띄우고 닫힐 때까지만 보관한다.
    private func showRecordingPreview(_ url: URL, pixelSize: CGSize, screen: NSScreen) {
        let preview = RecordingPreviewController(url: url, pixelSize: pixelSize, screen: screen,
                                                 avoiding: recordingPreviews.compactMap(\.window))
        preview.onClose = { [weak self] closed in
            self?.recordingPreviews.removeAll { $0 === closed }
            self?.updateActivationPolicy()
        }
        recordingPreviews.append(preview)
        updateActivationPolicy()
        NSApp.activate()
        preview.present()
    }

    /// 마이크 권한을 확인하고 처음이면 묻는다. 쓸 수 없으면 알리고 마이크 없이 녹화하게 한다.
    private func prepareMicrophone(on screen: NSScreen) async -> Bool {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            ToastPanel.show("마이크 권한이 없어 마이크 없이 녹화합니다", systemImage: "mic.slash.fill", tint: .orange,
                            duration: .seconds(3), on: screen)
            return false
        }
        guard AVCaptureDevice.default(for: .audio) != nil else {
            ToastPanel.show("연결된 마이크가 없어 마이크 없이 녹화합니다", systemImage: "mic.slash.fill", tint: .orange,
                            duration: .seconds(3), on: screen)
            return false
        }
        return true
    }

    /// 컨트롤 바의 버튼은 메뉴·단축키와 같은 중지·취소를 부른다.
    private func makeRecordingOverlay(screen: NSScreen, rect: CGRect?) -> RecordingOverlay {
        let overlay = RecordingOverlay(screen: screen, rect: rect, style: preferences.recordingRegionStyle)
        overlay.onStop = { [weak self] in self?.stopRecording() }
        overlay.onCancel = { [weak self] in self?.cancelRecording() }
        recordingOverlay = overlay
        return overlay
    }

    /// 준비 중에는 파일을 만들지 않고, 녹화가 시작된 뒤에는 종료 콜백을 기다린다.
    func stopRecording() {
        guard let recorder else { return }
        if recorder.phase == .preparing { cancelRecording() }
        else { recorder.stopRequested = true }
    }

    func cancelRecording() {
        if hasRecording { captureTask?.cancel() }
    }

    /// 녹화를 정리하고, 자르던 영상의 내보내기까지 마친 뒤 종료하게 한다.
    func prepareToQuit() async -> Bool {
        isQuitting = true
        guard await finishRecordingBeforeQuit() else {
            isQuitting = false
            return false
        }
        for preview in recordingPreviews { await preview.waitForExport() }
        return true
    }

    /// 일반 종료와 업데이트 재시작 모두 파일 확정 또는 취소 정리가 끝날 때까지 기다린다.
    private func finishRecordingBeforeQuit() async -> Bool {
        guard let recorder else { return true }
        if recorder.phase == .preparing {
            cancelRecording()
            await captureTask?.value
            return true
        }
        if recorder.phase == .recording && !recorder.stopRequested {
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = "진행 중인 녹화를 저장할까요?"
            alert.addButton(withTitle: "저장하고 종료")
            alert.addButton(withTitle: "녹화 버리고 종료").hasDestructiveAction = true
            alert.addButton(withTitle: "종료 취소").keyEquivalent = "\u{1b}"
            switch alert.runModal() {
            case .alertFirstButtonReturn: stopRecording()
            case .alertSecondButtonReturn:
                cancelRecording()
                await captureTask?.value
                return true
            default: return false
            }
        }
        await captureTask?.value
        return recorder.saved
    }

    /// 커서 아래 창을 강조하고 클릭한 창을 캡처한다. 드래그하면 영역 캡처와 같다
    func captureWindow() {
        run {
            guard let result = try await self.select(opensEditor: self.preferences.afterCaptureOpenEditor, windowMode: true) else { return }
            try await self.deliver(result)
        }
    }

    /// 커서가 있는 디스플레이 전체를 캡처한다
    func captureFullscreen() {
        run {
            let appName = NSWorkspace.shared.frontmostApplication?.localizedName
            guard let screen = NSScreen.underMouse, let shot = try await ScreenCapturer.capture(screens: [screen], includeAppWindows: self.preferences.includeAppWindows).first else {
                throw CaptureError.noDisplay
            }
            self.deliver(CaptureDocument(image: shot.image, scale: shot.scale, sourceAppName: appName), screen: screen)
        }
    }

    /// 고른 영역의 텍스트(QR 코드가 있으면 그 내용)를 인식해 클립보드에 복사한다
    func recognizeText() {
        run {
            guard let result = try await self.select(opensEditor: false) else { return }
            let image = result.rect.flatMap { result.shot.image.cropping(to: $0) } ?? result.shot.image
            let screen = result.shot.screen
            // 첫 인식은 시스템이 모델을 읽느라 오래 걸릴 수 있어, 늦어지면 진행 중임을 알린다
            let notice = Task {
                try await Task.sleep(for: .milliseconds(400))
                ToastPanel.show("텍스트 인식 중…", systemImage: "text.viewfinder", on: screen)
            }
            defer { notice.cancel() }
            let recognized = try await TextRecognizer.recognize(SendableImage(image))
            notice.cancel()

            guard let text = TextRecognizer.clipboardText(recognized, joinLines: self.preferences.ocrJoinLines) else {
                ToastPanel.show("인식된 텍스트가 없습니다", systemImage: "exclamationmark.triangle.fill", on: screen)
                return
            }
            self.exporter.copy(text: text)
            let kind = recognized.barcodes.isEmpty ? "텍스트" : "QR"
            ToastPanel.show("\(kind) 복사됨 · \(Self.preview(text))", on: screen)
        }
    }

    /// 멈춘 화면에서 확대경으로 픽셀을 골라 색을 복사한다 (클릭 HEX, ⇧클릭 RGB)
    func pickColor() {
        run {
            _ = try await self.select(opensEditor: false, colorMode: true)
        }
    }

    // 토스트에 보일 첫 줄 앞부분
    private static func preview(_ text: String, limit: Int = 30) -> String {
        let firstLine = text.split(separator: "\n").first.map(String.init) ?? text
        return firstLine.count > limit ? firstLine.prefix(limit) + "…" : firstLine
    }

    /// 이미지 파일을 에디터로 연다. DPI 정보로 Retina 배율을 추정한다
    func open(fileURL: URL) {
        guard let loaded = ImageLoader.load(url: fileURL) else {
            ToastPanel.show("이미지를 열 수 없습니다: \(fileURL.lastPathComponent)", systemImage: "xmark.octagon.fill")
            return
        }
        openEditor(CaptureDocument(image: loaded.image, scale: loaded.scale), screen: nil)
    }

    /// 파일 선택 창으로 이미지를 골라 각각 에디터로 연다
    func openWithPanel() {
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = preferences.saveFolder
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach(open(fileURL:))
    }

    /// 모든 디스플레이를 멈춘 화면 위에서 고르게 한다. 확대경 색상(Tab, 색 모드 클릭)은 여기서 복사하고 nil을 돌려준다
    /// 결과로 에디터를 열지 않으면 캡처 전에 쓰던 앱으로 포커스를 돌려준다
    /// windowMode면 멈춘 화면과 같은 순간의 창 목록으로 창을 고르게 하고, colorMode면 클릭으로 색을 고르게 한다
    /// immediate면 이미지를 기다리는 동안에도 영역 선택과 취소를 허용한다.
    private func select(opensEditor: Bool, windowMode: Bool = false, colorMode: Bool = false, immediate: Bool = false) async throws -> SelectionResult? {
        let started = ContinuousClock.now
        let previousApp = NSWorkspace.shared.frontmostApplication
        let includeAppWindows = preferences.includeAppWindows
        let windows = windowMode ? WindowList.onScreen(includeAppWindows: includeAppWindows) : []
        var result: SelectionResult?
        do {
            if immediate {
                let overlay = SelectionOverlayController(screens: NSScreen.screens)
                result = try await overlay.runImmediate(includeAppWindows: includeAppWindows, startedAt: started)
            } else {
                let shots = try await ScreenCapturer.capture(includeAppWindows: includeAppWindows)
                let overlay = SelectionOverlayController(shots: shots, windows: windows, pickingColor: colorMode)
                result = try await overlay.run(startedAt: started)
            }
        } catch {
            if previousApp?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousApp?.activate(options: [])
            }
            throw error
        }
        if case .window(let id) = result?.pick {
            result?.appName = windows.first { $0.id == id }?.ownerName
        } else {
            result?.appName = previousApp?.localizedName
        }

        var color: (value: RGBAColor, asRGB: Bool)?
        if case .color(let value, let asRGB) = result?.pick { color = (value, asRGB) }
        if result == nil || color != nil || !opensEditor,
           previousApp?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp?.activate(options: [])
        }
        // 토스트는 오버레이보다 낮은 레벨이라 오버레이가 닫힌 뒤에 띄운다
        if let color {
            exporter.copy(color: color.value, asRGB: color.asRGB, screen: result?.shot.screen)
            return nil
        }
        return result
    }

    // 권한 확인, 중복 실행 방지, 오류 알림을 공통 처리한다
    private func run(_ body: @escaping @MainActor () async throws -> Void) {
        guard !isCapturing else { return }
        // 권한 대화상자의 중첩 이벤트 루프에서도 다른 캡처를 시작하지 않는다.
        isCapturing = true
        guard ensurePermission() else {
            isCapturing = false
            return
        }
        captureTask = Task {
            do {
                try Task.checkCancellation()
                try await body()
            } catch is CancellationError {
                // 취소된 캡처는 오류 알림 없이 종료한다.
            } catch {
                Log.capture.error("캡처 실패: \(error.localizedDescription, privacy: .public)")
                ToastPanel.show("캡처 실패: \(error.localizedDescription)", systemImage: "xmark.octagon.fill")
            }
            captureTask = nil
            isCapturing = false
        }
    }

    // 고른 창은 그 창만 다시 캡처하고, 영역·디스플레이는 멈춘 화면을 크롭한다
    private func deliver(_ result: SelectionResult) async throws {
        try Task.checkCancellation()
        if case .area(let rect) = result.pick, let id = result.shot.screen.displayID {
            lastRegion = CaptureRegion(id: id, width: result.shot.image.width, height: result.shot.image.height,
                                       scale: result.shot.scale, rect: rect)
        }
        if case .window(let id) = result.pick {
            let shot = try await ScreenCapturer.captureWindow(id: id, includeShadow: preferences.windowShadow)
            deliver(CaptureDocument(image: shot.image, scale: shot.scale, sourceAppName: result.appName), screen: result.shot.screen)
        } else {
            let document = CaptureDocument(
                image: result.shot.image, scale: result.shot.scale, state: EditState(crop: result.rect), sourceAppName: result.appName
            )
            deliver(document, screen: result.shot.screen)
        }
    }

    #if DEBUG
    /// 개발용: 창 하나를 캡처해 PNG로 쓴다 (그림자 켜기·끄기 결과 비교)
    func debugCaptureWindow(id: CGWindowID, shadow: Bool, to url: URL) {
        Task {
            do {
                let shot = try await ScreenCapturer.captureWindow(id: id, includeShadow: shadow)
                try ImageEncoder.pngData(shot.image, scale: shot.scale)?.write(to: url)
            } catch {
                Log.capture.error("창 캡처 실패: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
    #endif

    /// 설정에 따라 에디터를 열고, 복사·저장은 백그라운드 인코딩 후 처리한다
    private func deliver(_ document: CaptureDocument, screen: NSScreen) {
        if preferences.afterCaptureOpenEditor { _ = openEditor(document, screen: screen) }
        let copy = preferences.afterCaptureCopy
        let save = preferences.afterCaptureSave
        guard copy || save, let image = DocumentRenderer.render(image: document.image, state: document.state, scale: document.scale) else { return }

        document.exportSession.enqueue { [exporter] existing in
            await exporter.export(
                image, scale: document.scale, copy: copy, save: save, overwriting: existing, appName: document.sourceAppName, screen: screen
            )
        }
    }

    /// 이미지를 끌어다 놓거나 붙여넣을 빈 캔버스를 띄운다. 이미 떠 있으면 그 창을 앞으로 가져온다
    func openBlankCanvas() {
        if let blankCanvas {
            NSApp.activate()
            blankCanvas.present()
            return
        }
        let blank = BlankCanvasWindowController(screen: NSScreen.underMouse, avoiding: editors.compactMap(\.window))
        blank.onImages = { [weak self, weak blank] images in
            guard let self, let blank else { return }
            fill(blank, with: images)
        }
        blank.onClose = { [weak self] in
            self?.blankCanvas = nil
            self?.updateActivationPolicy()
        }
        blankCanvas = blank
        updateActivationPolicy()
        NSApp.activate()
        blank.present()
    }

    // 빈 캔버스에 받은 이미지를 각각 에디터로 열고 빈 캔버스를 닫는다
    // 에디터를 먼저 열어야 열린 창이 없는 순간이 생기지 않아 Dock 아이콘이 깜빡이지 않는다
    private func fill(_ blank: BlankCanvasWindowController, with images: [LoadedImage]) {
        let screen = blank.window?.screen
        images.forEach { openEditor(CaptureDocument(image: $0.image, scale: $0.scale), screen: screen) }
        blank.close()
    }

    /// 문서를 화면에 고정한다. 핀은 Dock 아이콘(활성화 정책)에 영향을 주지 않는다
    func pin(_ document: CaptureDocument, screen: NSScreen?) {
        guard let image = DocumentRenderer.render(image: document.image, state: document.state, scale: document.scale) else {
            ToastPanel.show("이미지 변환 실패", systemImage: "xmark.octagon.fill")
            return
        }
        let pin = PinPanel(document: document, image: image, exporter: exporter, screen: screen)
        pin.onClose = { [weak self] closed in self?.pins.removeAll { $0 === closed } }
        pin.onEdit = { [weak self] document, screen in self?.openEditor(document, screen: screen) }
        pins.append(pin)
        pin.orderFrontRegardless()
    }

    @discardableResult
    func openEditor(_ document: CaptureDocument, screen: NSScreen?) -> EditorWindowController {
        let editor = EditorWindowController(
            document: document, preferences: preferences, exporter: exporter, screen: screen, avoiding: editors.compactMap(\.window)
        )
        editor.onClose = { [weak self] closed in
            self?.editors.removeAll { $0 === closed }
            self?.updateActivationPolicy()
        }
        editor.onOpenFiles = { [weak self] urls in urls.forEach { self?.open(fileURL: $0) } }
        editor.onPin = { [weak self] document, screen in self?.pin(document, screen: screen) }
        editors.append(editor)
        updateActivationPolicy()
        NSApp.activate()
        editor.present()
        return editor
    }

    /// 에디터·빈 캔버스·녹화 미리보기가 열려 있을 때만 Dock 아이콘과 메뉴 막대를 보인다
    private func updateActivationPolicy() {
        NSApp.setActivationPolicy(editors.isEmpty && blankCanvas == nil && recordingPreviews.isEmpty ? .accessory : .regular)
    }
}
