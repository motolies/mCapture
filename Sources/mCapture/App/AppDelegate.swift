import AppKit
import MCaptureCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let preferences = Preferences.shared
    private let hotKeys = HotKeyCenter()
    private let sleepPreventer = SleepPreventer()
    private lazy var exporter = Exporter(preferences: preferences)
    private lazy var coordinator = CaptureCoordinator(preferences: preferences, exporter: exporter)
    private lazy var settings = SettingsWindowController(findFile: fileFinder, gestures: gestures, updates: updates)
    private lazy var fileFinder = FindFileController(preferences: preferences, exporter: exporter)
    private lazy var systemMonitor = SystemMonitorController(preferences: preferences)
    private lazy var gestures = GestureService(preferences: preferences)
    private lazy var updates = UpdateController(preferences: preferences)
    private let termination = TerminationRace()
    /// 종료가 확정되면 새 버전으로 다시 연다
    private var relaunchesAfterTermination = false
    /// 종료 절차가 시작됐는지 (한 번 시작하면 되돌리지 않는다)
    private var isTerminating = false
    private var statusItem: StatusItemController?
    // 실행이 끝나기 전에 받은 URL. 실행을 마치면 nil
    private var pendingURLs: [URL]? = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        DragOutFiles.clear()
        NSApp.mainMenu = MainMenu.build(appDelegate: self)
        statusItem = StatusItemController(preferences: preferences, sleepPreventer: sleepPreventer, updates: updates) { [weak self] action in
            self?.perform(action)
        }

        // 메뉴바 아이콘 다음에 만들어 왼쪽에 CPU·MEM 항목이 놓인다
        systemMonitor.start()

        SelectionOverlayController.prepare()
        ScreenCapturer.prepare(excludingWindowIDs: SelectionOverlayController.preparedWindowIDs)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refreshCapturePreparation), name: NSWorkspace.didWakeNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refreshCapturePreparation), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(invalidateCapturePreparation), name: NSWorkspace.willSleepNotification, object: nil
        )

        hotKeys.onAction = { [weak self] action in self?.perform(action.appAction) }
        hotKeys.install()
        registerHotKeys()
        NotificationCenter.default.addObserver(forName: .mcaptureHotKeyRecording, object: nil, queue: .main) { [weak self] note in
            let recording = (note.object as? Bool) == true
            MainActor.assumeIsolated {
                if recording {
                    self?.hotKeys.unregisterAll()
                } else {
                    self?.registerHotKeys()
                }
                // 키를 녹화하는 동안 제스처가 키를 보내면 레코더에 섞여 들어가므로 동작을 멈춘다
                self?.gestures.actionsPaused = recording
            }
        }
        Log.app.info("\(AppVariant.current.displayName, privacy: .public) 시작")
        fileFinder.startIndexingIfEnabled()

        gestures.onAction = { [weak self] binding in self?.performGesture(binding) }
        // 캡처 오버레이나 대화상자(열기 패널·권한 안내)가 떠 있으면 제스처로 또 열지 않는다
        gestures.shouldIgnoreActions = { [weak self] in self?.coordinator.isCapturing == true || NSApp.modalWindow != nil }
        gestures.start()

        // 인식 실패한 디스플레이가 이미 꽂힌 채로 앱이 시작됐을 수 있다
        DisplayRecovery.scheduleAutomaticCheck()

        updates.onRestart = { [weak self] in self?.restart() }
        updates.start()

        let pending = pendingURLs ?? []
        pendingURLs = nil
        pending.forEach(handle)
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        refreshCapturePreparation(notification)
        // 디스플레이가 연결됐을 수 있다. 자동 복구가 켜져 있으면 인식 실패한 연결을 찾아 복구한다
        DisplayRecovery.scheduleAutomaticCheck()
    }

    /// 화면 ID와 배치가 같아도 Space 소속을 잃을 수 있으므로 복귀 시 창을 다시 만든다.
    @objc private func refreshCapturePreparation(_ notification: Notification) {
        invalidateCapturePreparation(notification)
        SelectionOverlayController.prepare()
        ScreenCapturer.prepare(excludingWindowIDs: SelectionOverlayController.preparedWindowIDs)
    }

    /// 진행 중 캡처를 취소하고 이전 화면 환경의 창·필터를 함께 폐기한다.
    @objc private func invalidateCapturePreparation(_ notification: Notification) {
        ScreenCapturer.invalidate()
        SelectionOverlayController.invalidatePreparedPanels(reason: notification.name.rawValue)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// 종료 전에 파일 찾기 인덱스의 바뀐 내용을 저장한다. 2초 안에 못 끝내도 종료한다.
    /// 제스처는 먼저 멈춘다 (저장을 기다리는 동안 제스처가 캡처를 시작하지 않게)
    /// 다시 시작 요청이 있었으면 종료가 확정된 이때 다시 여는 도우미를 띄운다
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        isTerminating = true
        gestures.stop()
        let fileFinder = fileFinder
        systemMonitor.stop()
        termination.start(timeout: .seconds(2), save: {
            await fileFinder.saveBeforeQuit()
        }, reply: { [weak self] in
            if self?.relaunchesAfterTermination == true { AppRelauncher.relaunchAfterExit() }
            NSApp.reply(toApplicationShouldTerminate: true)
        })
        return .terminateLater
    }

    /// 평소 종료와 같은 길로 끝낸 뒤 새 버전으로 다시 연다
    private func restart() {
        relaunchesAfterTermination = true
        NSApp.terminate(nil)
        // 대화상자가 떠 있어 종료가 시작되지 않았으면, 나중에 그냥 종료할 때 다시 열리지 않게 거둔다
        if !isTerminating { relaunchesAfterTermination = false }
    }

    /// 실행 중에 앱을 다시 실행하면(Finder·Spotlight·Dock 아이콘 클릭) 빈 캔버스를 띄운다. 처음 실행할 때는 불리지 않는다
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        perform(.blankCanvas)
        return false
    }

    /// 파일이나 URL로 앱을 실행하면 applicationDidFinishLaunching보다 먼저 불리므로, 메뉴·상태 아이템을 만든 뒤 처리하도록 모아 둔다
    func application(_ application: NSApplication, open urls: [URL]) {
        if pendingURLs != nil {
            pendingURLs?.append(contentsOf: urls)
        } else {
            urls.forEach(handle)
        }
    }

    // MARK: - 동작

    /// 메뉴·전역 단축키·URL·제스처가 함께 쓰는 동작 실행. 동작을 실제 객체로 분기하는 유일한 곳
    func perform(_ action: AppAction) {
        switch action {
        case .captureArea: coordinator.captureArea()
        case .captureFullscreen: coordinator.captureFullscreen()
        case .captureWindow: coordinator.captureWindow()
        case .recognizeText: coordinator.recognizeText()
        case .pickColor: coordinator.pickColor()
        case .findFile: fileFinder.toggle()
        case .centerWindow: WindowCenterer.centerFocusedWindowOnMouseScreen()
        case .openImage: coordinator.openWithPanel()
        case .openSaveFolder: exporter.openSaveFolder()
        case .showSettings: settings.present()
        case .toggleSleepPrevention: statusItem?.toggleSleepPrevention()
        case .blankCanvas: coordinator.openBlankCanvas()
        }
    }

    /// 메인 메뉴 항목의 공용 대상. 항목의 representedObject에 AppAction의 rawValue가 들어 있다
    @objc func performMenuAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let action = AppAction(rawValue: raw) else { return }
        perform(action)
    }

    /// 제스처 바인딩의 동작을 실행한다. 키 보내기는 권한이 없으면 안내만 하고, 클릭 제스처면 버튼을 뗀 뒤 보낸다
    private func performGesture(_ binding: GestureBinding) {
        switch binding.action {
        case .app(let name):
            guard let appAction = AppAction(rawValue: name) else {
                Log.gesture.error("알 수 없는 동작: \(name, privacy: .public)")
                return
            }
            perform(appAction)
        case .sendKeys(let chord):
            if !KeySender.send(chord, afterClick: binding.spec.gesture.kind == .click) {
                let permission = AccessibilityPermission.settingsItemName
                Log.gesture.error("\(permission, privacy: .public) 권한이 없어 키를 보내지 못함: \(chord.stringValue, privacy: .public)")
                ToastPanel.show(
                    "\(permission) 권한이 없어 \(chord.displayString)를 보내지 못했습니다 — 설정 › 제스처에서 허용하세요",
                    systemImage: "exclamationmark.triangle.fill", tint: .orange, duration: .seconds(4)
                )
            }
        }
    }

    // MARK: - 내부

    /// 동작별 단축키를 등록한다. 앞 동작과 같은 조합이면(새 동작의 기본값이 바꾼 단축키와 겹칠 때 등) 등록하지 않고 알린다
    private func registerHotKeys() {
        var registered: [(action: HotKeyCenter.Action, spec: HotKeySpec)] = []
        var conflicts: [String] = []
        var failed = false
        for action in HotKeyCenter.Action.allCases {
            let spec = preferences.hotkey(for: action)
            if let owner = registered.first(where: { $0.spec == spec })?.action {
                hotKeys.unregister(action)
                Log.app.error("단축키 겹침 \(action.title, privacy: .public) = \(owner.title, privacy: .public): \(spec.stringValue, privacy: .public)")
                conflicts.append("\(action.title)(\(owner.title)와 같은 \(spec.displayString))")
            } else if hotKeys.register(spec, for: action) {
                registered.append((action, spec))
            } else {
                failed = true
            }
        }
        if !conflicts.isEmpty {
            ToastPanel.show("단축키가 겹쳐 꺼짐: \(conflicts.joined(separator: ", ")) — 설정에서 바꾸세요", systemImage: "exclamationmark.triangle.fill")
        } else if failed {
            ToastPanel.show("단축키 등록 실패 — 다른 앱과 겹치는지 확인하세요", systemImage: "exclamationmark.triangle.fill")
        }
    }

    /// Finder "다음으로 열기"로 받은 파일, mcapture://grab/area, grab/fullscreen, grab/window, ocr, color, window/center, find?q=, settings, open?path= (개발 빌드는 mcapture-dev://)
    private func handle(_ url: URL) {
        if url.isFileURL {
            coordinator.open(fileURL: url)
            return
        }
        guard url.scheme == AppVariant.current.urlScheme else { return }
        let command = url.pathComponents.first { $0 != "/" }
        switch (url.host, command) {
        case ("grab", "area"):
            perform(.captureArea)
        case ("grab", "fullscreen"):
            perform(.captureFullscreen)
        case ("grab", "window"):
            perform(.captureWindow)
        case ("ocr", _):
            perform(.recognizeText)
        case ("color", _):
            perform(.pickColor)
        case ("window", "center"):
            perform(.centerWindow)
        case ("settings", _):
            settings.present(tab: Self.queryValue(url, "tab").flatMap(SettingsTab.init(rawValue:)))
        case ("find", _):
            // 패널만 열고 검색어를 채운다. 다른 앱도 URL을 부를 수 있어 결과를 자동으로 열지 않는다.
            // 열려 있는 패널을 닫는 AppAction.findFile(토글)과 뜻이 달라 perform을 거치지 않는다
            #if DEBUG
            // 개발용: activate=0이면 앱을 활성화하지 않고 띄운다 (debug/find-key 시험이 다른 앱 입력에 방해받지 않게)
            fileFinder.show(query: Self.queryValue(url, "q"), activate: Self.queryValue(url, "activate") != "0")
            #else
            fileFinder.show(query: Self.queryValue(url, "q"))
            #endif
        case ("open", _):
            if let path = Self.queryPath(url) { coordinator.open(fileURL: URL(fileURLWithPath: path)) }
        #if DEBUG
        case ("debug", "snapshot"):
            if let path = Self.queryPath(url) { DebugSnapshot.write(to: URL(fileURLWithPath: path)) }
        case ("debug", "samples"):
            DebugSnapshot.addSamples()
        case ("debug", "paste"):
            DebugSnapshot.paste()
        case ("debug", "pin"):
            DebugSnapshot.pin()
        case ("debug", "inspect"):
            // ?tool=colorPicker|ruler&x=&y= (이미지 픽셀), x2·y2가 있으면 측정선
            let number = { (name: String) in Self.queryValue(url, name).flatMap(Double.init) }
            if let tool = Self.queryValue(url, "tool").flatMap(EditorState.Tool.init(rawValue:)), tool.isInspection,
               let x = number("x"), let y = number("y") {
                let end = number("x2").flatMap { x2 in number("y2").map { CGPoint(x: x2, y: $0) } }
                DebugSnapshot.inspect(tool: tool, point: CGPoint(x: x, y: y), end: end)
            }
        case ("debug", "awake"):
            // ?on=1 켜기, ?on=0 끄기, 값이 없으면 토글 (pmset -g assertions로 확인)
            switch Self.queryValue(url, "on") {
            case "1": statusItem?.setSleepPrevention(true)
            case "0": statusItem?.setSleepPrevention(false)
            default: statusItem?.toggleSleepPrevention()
            }
        case ("debug", "find-stats"):
            if let path = Self.queryPath(url) { fileFinder.debugWriteStats(to: URL(fileURLWithPath: path)) }
        case ("debug", "find-query"):
            if let text = Self.queryValue(url, "q"), let path = Self.queryPath(url) {
                fileFinder.debugWriteQuery(text, to: URL(fileURLWithPath: path))
            }
        case ("debug", "find-rebuild"):
            fileFinder.rebuild()
        case ("debug", "find-key"):
            // 열린 파일 찾기 창에 키를 흉내 낸다: ?cmd=moveLeft: 필드 명령, ?text= 글자 입력, ?key=51&mods=cmd,shift 수식키 조합
            fileFinder.debugKey(command: Self.queryValue(url, "cmd"), text: Self.queryValue(url, "text"),
                                keyCode: Self.queryValue(url, "key").flatMap(UInt16.init), modifiers: Self.queryValue(url, "mods"))
        case ("debug", "monitor-stats"):
            // ?path= 상태 JSON, ?image= 메뉴바 글자 이미지 PNG
            if let path = Self.queryPath(url) { systemMonitor.debugWriteStats(to: URL(fileURLWithPath: path)) }
            if let image = Self.queryValue(url, "image") { systemMonitor.debugWriteItemImages(to: URL(fileURLWithPath: (image as NSString).expandingTildeInPath)) }
        case ("debug", "monitor-smc"):
            if let path = Self.queryPath(url) { systemMonitor.debugWriteSMC(to: URL(fileURLWithPath: path)) }
        case ("debug", "monitor-show"):
            // ?kind=cpu|memory 팝오버 토글, path가 있으면 1.5초 뒤 내용을 PNG로, cores=N이면 코어 링을 그 수로 흉내
            CPUDetailView.debugCoreCount = Self.queryValue(url, "cores").flatMap(Int.init)
            if let kind = Self.queryValue(url, "kind").flatMap(MonitorStatusItem.Kind.init(rawValue:)) {
                systemMonitor.debugShow(kind: kind, snapshotTo: Self.queryPath(url).map { URL(fileURLWithPath: $0) },
                                        synthetic: Self.queryValue(url, "synthetic") == "1", tab: Self.queryValue(url, "tab").flatMap(Int.init))
            }
        case ("debug", "window"):
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if let id = items.first(where: { $0.name == "id" })?.value.flatMap(CGWindowID.init), let path = Self.queryPath(url) {
                coordinator.debugCaptureWindow(id: id, shadow: items.first { $0.name == "shadow" }?.value != "0", to: URL(fileURLWithPath: path))
            }
        case ("debug", "gesture"):
            // ?spec=mouse+3+tap 합성 제스처를 넣는다 (녹음 중이면 녹음으로, 아니면 바인딩 실행)
            if let spec = Self.queryValue(url, "spec").flatMap(GestureSpec.init(string:)) { gestures.debugInject(spec) }
        case ("debug", "gesture-stats"):
            // ?path= 제스처 서비스 상태 JSON
            if let path = Self.queryPath(url) { Self.writeJSON(gestures.debugStats(), to: URL(fileURLWithPath: path)) }
        case ("debug", "gesture-record"):
            // 설정 제스처 탭의 녹음 버튼을 누른 것과 같다
            settings.debugToggleGestureRecording()
        case ("debug", "display-status"):
            // ?path= 외부 디스플레이 복구 하위 메뉴 항목과, 연결마다 직접 읽은 EDID가 시스템 것과 같은지 JSON (읽기만 한다)
            if let path = Self.queryPath(url) {
                Task { Self.writeJSON(await DisplayRecovery.debugStatus(), to: URL(fileURLWithPath: path)) }
            }
        case ("debug", "accessibility-request"):
            // 설정 제스처 탭의 권한 "시스템 설정 열기" 버튼을 누른 것과 같다 (tccd 로그로 요청·목록 등록을 확인)
            AccessibilityPermission.request()
        #endif
        default:
            Log.app.error("알 수 없는 URL: \(url.absoluteString, privacy: .public)")
        }
    }

    // ?path= 값을 ~ 확장해 돌려준다
    private static func queryPath(_ url: URL) -> String? {
        queryValue(url, "path").map { ($0 as NSString).expandingTildeInPath }
    }

    // 쿼리 값 하나를 돌려준다
    private static func queryValue(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    #if DEBUG
    // 디버그 상태를 JSON 파일로 쓴다
    private static func writeJSON(_ object: [String: Any], to url: URL) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: url)
    }
    #endif
}
