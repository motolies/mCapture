import AppKit
import Combine
import MCaptureCore

/// 메뉴바 아이콘과 메뉴
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let preferences: Preferences
    private let sleepPreventer: SleepPreventer
    private let updates: UpdateController
    /// 전역 단축키가 있는 동작의 메뉴 항목. 메뉴를 열 때 단축키를 제목 옆에 표시한다
    private let hotkeyItems: [(action: HotKeyCenter.Action, item: ClosureMenuItem)]
    /// 잠자기 방지 켜기·끄기. 켜져 있으면 체크 표시
    private let sleepItem = NSMenuItem(title: "잠자기 방지", action: nil, keyEquivalent: "")
    private var recordingItems: [NSMenuItem] = []
    /// 인식 실패한 외부 디스플레이를 고르는 하위 메뉴. 열 때마다 스스로 항목을 다시 만든다
    private let displayRecovery = DisplayRecoveryMenu()
    /// 메뉴 맨 위의 업데이트 안내와 구분선. 알릴 것이 있을 때만 보인다
    private lazy var updateItem = ClosureMenuItem("", modifiers: []) { [weak self] in self?.performUpdate() }
    private let updateSeparator = NSMenuItem.separator()
    private lazy var checkUpdateItem = ClosureMenuItem("업데이트 확인", modifiers: []) { [weak self] in self?.updates.checkNow() }
    /// 아이콘·툴팁·메뉴에 반영한 업데이트 상태
    private var updateStatus: UpdateStatus = .disabled
    private var updateSubscription: AnyCancellable?

    /// perform은 메뉴 항목이 고른 공용 동작을 실행한다 (AppDelegate.perform)
    init(preferences: Preferences, sleepPreventer: SleepPreventer, updates: UpdateController, perform: @escaping (AppAction) -> Void) {
        self.preferences = preferences
        self.sleepPreventer = sleepPreventer
        self.updates = updates
        hotkeyItems = HotKeyCenter.Action.allCases.map { action in
            (action, ClosureMenuItem(action.title, modifiers: []) { perform(action.appAction) })
        }
        super.init()

        let menu = NSMenu()
        menu.delegate = self
        // "업데이트 확인"을 직접 비활성으로 두기 위해 끈다 (켜져 있으면 동작이 있는 항목을 늘 활성으로 되돌린다)
        menu.autoenablesItems = false
        menu.addItem(updateItem)
        menu.addItem(updateSeparator)
        func item(_ action: AppAction) -> NSMenuItem {
            if let registered = hotkeyItems.first(where: { $0.action.appAction == action }) { return registered.item }
            return ClosureMenuItem(action.title, modifiers: []) { perform(action) }
        }
        func group(_ title: String, _ actions: [AppAction]) -> NSMenuItem {
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            actions.map(item).forEach(submenu.addItem)
            parent.submenu = submenu
            return parent
        }
        recordingItems = [item(.stopRecording), item(.cancelRecording), .separator()]
        for control in recordingItems {
            control.isHidden = true
            menu.addItem(control)
        }
        menu.addItem(item(.captureArea))
        menu.addItem(item(.recapture))
        menu.addItem(item(.captureFullscreen))
        menu.addItem(item(.captureWindow))
        let advanced = group("고급 캡처", [.scrollCapture])
        advanced.submenu?.insertItem(group("지연 캡처", [.delay3, .delay5, .delay10]), at: 0)
        advanced.submenu?.addItem(group("화면 녹화 · GIF", [.recordArea, .recordScreen, .gifArea, .gifScreen]))
        menu.addItem(advanced)
        menu.addItem(item(.recognizeText))
        menu.addItem(item(.pickColor))
        menu.addItem(.separator())
        menu.addItem(item(.captureHistory))
        menu.addItem(group("이미지 도구", [.openImage, .blankCanvas, .stitchImages, .compareImages]))
        menu.addItem(item(.findFile))
        menu.addItem(item(.clipboardHistory))
        menu.addItem(item(.commandPalette))
        menu.addItem(group("창 관리", WindowLayout.allCases.compactMap { AppAction(rawValue: $0.rawValue) }))
        let sleepMenu = NSMenu(title: "잠자기 방지")
        let modes: [AppAction] = [.sleep30, .sleep60, .sleep120, .sleepUntil, .sleepAlways, .sleepOff]
        modes.map(item).forEach(sleepMenu.addItem)
        sleepItem.submenu = sleepMenu
        sleepPreventer.onChange = { [weak self] in
            guard let self else { return }
            if self.sleepPreventer.isActive { self.updateSleepTitle() }
            else { self.updateAppearance() }
        }
        menu.addItem(sleepItem)
        menu.addItem(displayRecovery.item)
        menu.addItem(.separator())
        menu.addItem(item(.openSaveFolder))
        menu.addItem(ClosureMenuItem("설정…", keyEquivalent: ",") { perform(.showSettings) })
        checkUpdateItem.isHidden = !updates.isEnabled
        menu.addItem(checkUpdateItem)
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("\(AppVariant.current.displayName) 종료") { NSApp.terminate(nil) })
        statusItem.menu = menu
        // 구독하면 지금 값으로 바로 한 번 불려 아이콘까지 그린다
        updateSubscription = updates.$status.combineLatest(updates.$isBusy).sink { [weak self] status, isBusy in
            self?.showUpdate(status, isBusy: isBusy)
        }
    }

    /// 메뉴를 열 때 현재 단축키를 항목 옆에 표시한다
    func menuNeedsUpdate(_ menu: NSMenu) {
        for (action, item) in hotkeyItems {
            item.title = "\(action.title)\t\(preferences.hotkey(for: action).displayString)"
        }
        updateAppearance()
    }

    /// 녹화 중에는 중지·취소를 최상단으로 올리고 메뉴바에도 경과 시간을 표시한다.
    func showRecording(_ status: RecordingStatus?) {
        let label = status?.label
        for control in recordingItems { control.isHidden = label == nil }
        statusItem.length = label == nil ? NSStatusItem.squareLength : NSStatusItem.variableLength
        statusItem.button?.imagePosition = label == nil ? .imageOnly : .imageLeading
        statusItem.button?.title = label.map { " ● " + $0 } ?? ""
    }

    func showDisplayRecovery() {
        displayRecovery.item.submenu?.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    func startSleepTimer(minutes: Int) {
        setSleepPrevention(true, until: Date().addingTimeInterval(Double(minutes * 60)))
    }

    func chooseSleepDeadline() {
        let picker = NSDatePicker(frame: NSRect(x: 0, y: 0, width: 280, height: 28))
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        picker.datePickerStyle = .textFieldAndStepper
        picker.minDate = Date()
        picker.dateValue = Date().addingTimeInterval(3600)
        let alert = NSAlert()
        alert.messageText = "잠자기 방지 종료 시각"
        alert.accessoryView = picker
        alert.addButton(withTitle: "시작")
        alert.addButton(withTitle: "취소")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            setSleepPrevention(true, until: picker.dateValue)
        }
    }

    private func updateSleepTitle() {
        if let end = sleepPreventer.deadline {
            sleepItem.title = "잠자기 방지 · " + SleepPreventer.remaining(until: end) + " 남음"
        }
    }

    /// 잠자기 방지를 켜거나 끄고 아이콘에 반영한다. 켜지 못하면 알린다
    func setSleepPrevention(_ active: Bool, until date: Date? = nil) {
        let success = active ? sleepPreventer.start(until: date) : sleepPreventer.setActive(false)
        if !success {
            ToastPanel.show("잠자기 방지를 켜지 못했습니다", systemImage: "exclamationmark.triangle.fill")
        }
        updateAppearance()
    }

    func toggleSleepPrevention() {
        setSleepPrevention(!sleepPreventer.isActive)
    }

    /// 업데이트 상태를 메뉴 항목과 아이콘에 반영한다. 메뉴를 열지 않아도 상태가 바뀌면 바로 불린다
    private func showUpdate(_ status: UpdateStatus, isBusy: Bool) {
        updateStatus = status
        switch status {
        case let .ready(version, _): updateItem.title = "다시 시작하여 \(version) 적용"
        case let .blocked(version): updateItem.title = "새 버전 \(version) — 직접 설치 필요"
        case .disabled, .idle, .checking, .downloading, .failed: break
        }
        updateItem.isHidden = !status.isShown
        updateSeparator.isHidden = !status.isShown
        checkUpdateItem.isEnabled = !isBusy
        updateAppearance()
    }

    /// 업데이트 안내 항목을 눌렀을 때: 바꿔 두었으면 다시 시작하고, 바꿀 수 없으면 릴리스 페이지를 연다
    private func performUpdate() {
        switch updateStatus {
        case .ready: updates.restart()
        case .blocked: updates.openReleasePage()
        case .disabled, .idle, .checking, .downloading, .failed: break
        }
    }

    /// 잠자기 방지와 업데이트 상태를 아이콘 색·툴팁·체크 표시에 반영한다
    /// 켜지면 초록을 입힌 비템플릿 이미지로 바꾼다. 템플릿 이미지는 메뉴바가 단색으로 칠해 색이 남지 않는다
    private func updateAppearance() {
        let active = sleepPreventer.isActive
        sleepItem.state = active ? .on : .off
        sleepItem.title = active ? "잠자기 방지 · 무기한" : "잠자기 방지"
        if active { updateSleepTitle() }
        guard let button = statusItem.button else { return }
        // 개발 빌드는 사용 중인 앱과 메뉴바에서 구분되도록 다른 아이콘을 쓴다
        let symbol = AppVariant.current == .dev ? "hammer" : "camera.viewfinder"
        let base = NSImage(systemSymbolName: symbol, accessibilityDescription: AppVariant.current.displayName)
        let image = active ? base?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.systemGreen])) : base
        image?.isTemplate = !active
        button.image = updateStatus.isShown ? image.map { Self.badged($0, color: active ? .systemGreen : .black) } : image
        // 아이콘에 마우스를 올리면 어떤 변형의 몇 버전이 떠 있는지 보인다
        let version = "\(AppVariant.current.displayName) \(AppVersion.current.displayString)"
        var toolTip = active ? "\(version) — 잠자기 방지 켜짐" : version
        switch updateStatus {
        case let .ready(version, _): toolTip += " — 다시 시작하면 \(version)"
        case let .blocked(version): toolTip += " — 새 버전 \(version) 직접 설치 필요"
        case .disabled, .idle, .checking, .downloading, .failed: break
        }
        button.toolTip = toolTip
    }

    /// 아이콘 오른쪽 위에 작은 점을 겹친 이미지. 템플릿 여부는 원래 아이콘을 따르므로, 템플릿이면 메뉴바가 점까지 함께 칠한다
    static func badged(_ icon: NSImage, color: NSColor) -> NSImage {
        let image = NSImage(size: icon.size, flipped: false) { rect in
            icon.draw(in: rect)
            let dot = NSRect(x: rect.maxX - 5, y: rect.maxY - 5, width: 5, height: 5)
            // 아이콘 선과 붙어 보이지 않게 점 둘레를 비운다
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1, dy: -1)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            color.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        image.isTemplate = icon.isTemplate
        image.accessibilityDescription = icon.accessibilityDescription
        return image
    }
}
