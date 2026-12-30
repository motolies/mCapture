import Foundation
import MCaptureCore

/// 에디터에서 Esc로 창을 닫을 때 수행할 동작
enum EscAction: String, CaseIterable, Identifiable {
    case copy
    case save
    case copySave
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .copy: "클립보드에 복사"
        case .save: "파일로 저장"
        case .copySave: "복사하고 저장"
        case .none: "아무것도 안 함"
        }
    }
}

/// 녹화하는 동안 영역 밖을 표시하는 방식
enum RecordingRegionStyle: String, CaseIterable, Identifiable {
    case dimBorder
    case border
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dimBorder: "어둡게 + 테두리"
        case .border: "테두리만"
        case .none: "표시 안 함"
        }
    }
}

/// 녹화를 저장한 뒤의 동작
enum RecordingCompletion: String, CaseIterable, Identifiable {
    case preview
    case finder
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .preview: "미리보기"
        case .finder: "Finder에서 보기"
        case .none: "아무것도 안 함"
        }
    }
}

extension Notification.Name {
    /// 설정에서 단축키 녹화를 시작(object: true)하거나 끝냈을(false) 때
    /// 녹화 중에는 전역 단축키를 해제하고, 끝나면 저장된 설정으로 다시 등록한다
    static let mcaptureHotKeyRecording = Notification.Name("mcaptureHotKeyRecording")
}

/// UserDefaults 기반 설정. SwiftUI 설정 화면은 같은 키를 @AppStorage로 직접 쓴다
@MainActor
final class Preferences {
    static let shared = Preferences()

    enum Key {
        static let hotkeyClipboardHistory = "hotkeyClipboardHistory"
        static let hotkeyCommandPalette = "hotkeyCommandPalette"
        static let hotkeyRecapture = "hotkeyRecapture"
        static let hotkeyRecordArea = "hotkeyRecordArea"
        static let hotkeyStopRecording = "hotkeyStopRecording"
        static let recordingCountdown = "recordingCountdown"
        static let recordingRegionStyle = "recordingRegionStyle"
        static let recordingFrameRate = "recordingFrameRate"
        static let recordingMaxEdge = "recordingMaxEdge"
        static let recordingCodec = "recordingCodec"
        static let recordingSystemAudio = "recordingSystemAudio"
        static let recordingMicrophone = "recordingMicrophone"
        static let recordingClicks = "recordingClicks"
        static let recordingKeys = "recordingKeys"
        static let recordingCompletion = "recordingCompletion"
        static let systemAlerts = "systemAlerts"
        static let clipboardEnabled = "clipboardEnabled"
        static let historyIndexing = "historyIndexing"
        static let historyEnabled = "historyEnabled"
        static let saveFolder = "saveFolder"
        static let fileNameTemplate = "fileNameTemplate"
        static let afterCaptureCopy = "afterCaptureCopy"
        static let afterCaptureSave = "afterCaptureSave"
        static let afterCaptureOpenEditor = "afterCaptureOpenEditor"
        static let escAction = "escAction"
        static let ocrJoinLines = "ocrJoinLines"
        static let windowShadow = "windowShadow"
        static let includeAppWindows = "includeAppWindows"
        static let hotkeyArea = "hotkeyArea"
        static let hotkeyFullscreen = "hotkeyFullscreen"
        static let hotkeyWindow = "hotkeyWindow"
        static let hotkeyOcr = "hotkeyOcr"
        static let hotkeyColor = "hotkeyColor"
        static let hotkeyFindFile = "hotkeyFindFile"
        static let hotkeyCenterWindow = "hotkeyCenterWindow"
        static let annotationColor = "annotationColor"
        static let annotationSize = "annotationSize"
        static let annotationTextFont = "annotationTextFont"
        static let annotationTextBackground = "annotationTextBackground"
        static let annotationRedactMode = "annotationRedactMode"
        static let findFileEnabled = "findFileEnabled"
        static let findFileRoots = "findFileRoots"
        static let findFileExclusions = "findFileExclusions"
        static let findFileIncludeHidden = "findFileIncludeHidden"
        static let findFileFirstScanNotified = "findFileFirstScanNotified"
        static let monitorCPUVisible = "monitorCPUVisible"
        static let monitorMemoryVisible = "monitorMemoryVisible"
        static let monitorNetworkVisible = "monitorNetworkVisible"
        static let monitorNetworkPerSecond = "monitorNetworkPerSecond"
        static let monitorNetworkAlert = "monitorNetworkAlert"
        static let monitorNetworkThreshold = "monitorNetworkThreshold"
        static let monitorNetworkThresholdUnit = "monitorNetworkThresholdUnit"
        static let monitorCPUAlert = "monitorCPUAlert"
        static let monitorCPUThreshold = "monitorCPUThreshold"
        static let monitorMemoryAlert = "monitorMemoryAlert"
        static let monitorMemoryThreshold = "monitorMemoryThreshold"
        static let gestureEnabled = "gestureEnabled"
        static let gestureBindings = "gestureBindings"
        static let displayAutoRecovery = "displayAutoRecovery"
        static let updateAutoCheck = "updateAutoCheck"
    }

    /// 저장 폴더와 단축키 기본값은 실행 변형(사용 중인 앱 / 개발 빌드)마다 다르다
    enum Default {
        static var saveFolder: String { AppVariant.current.defaultSaveFolder }
        static var hotkeyArea: String { AppVariant.current.defaultHotkey(key: "4") }
        static var hotkeyFullscreen: String { AppVariant.current.defaultHotkey(key: "1") }
        static var hotkeyWindow: String { AppVariant.current.defaultHotkey(key: "3") }
        static var hotkeyOcr: String { AppVariant.current.defaultHotkey(key: "5") }
        static var hotkeyColor: String { AppVariant.current.defaultHotkey(key: "6") }
        static var hotkeyFindFile: String { AppVariant.current.defaultHotkey(key: "f") }
        static var hotkeyCenterWindow: String { AppVariant.current.defaultHotkey(key: "c") }
        static let annotationColor = "#FF3B30"
        static let findFileRoots = ["~", "/Applications", "/System/Applications"]
        static let monitorCPUThreshold = 80
        static let monitorMemoryThreshold = 80
        static let monitorNetworkThreshold = 100
    }

    /// 시스템 모니터 컨트롤러가 설정 키를 KVO로 지켜보는 데 쓴다
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.historyEnabled: true,
            Key.historyIndexing: true,
            Key.clipboardEnabled: false,
            Key.systemAlerts: false,
            Key.recordingCountdown: 3,
            Key.recordingRegionStyle: RecordingRegionStyle.dimBorder.rawValue,
            Key.recordingFrameRate: 30,
            Key.recordingMaxEdge: 3840,
            Key.recordingCodec: RecordingCodec.h264.rawValue,
            Key.recordingSystemAudio: false,
            Key.recordingMicrophone: false,
            Key.recordingClicks: false,
            Key.recordingKeys: false,
            Key.recordingCompletion: RecordingCompletion.preview.rawValue,
            Key.saveFolder: Default.saveFolder,
            Key.fileNameTemplate: FileNaming.defaultTemplate,
            Key.afterCaptureCopy: true,
            Key.afterCaptureSave: true,
            Key.afterCaptureOpenEditor: true,
            Key.escAction: EscAction.copy.rawValue,
            Key.ocrJoinLines: false,
            Key.windowShadow: true,
            Key.includeAppWindows: false,
            Key.hotkeyArea: Default.hotkeyArea,
            Key.hotkeyFullscreen: Default.hotkeyFullscreen,
            Key.hotkeyWindow: Default.hotkeyWindow,
            Key.hotkeyOcr: Default.hotkeyOcr,
            Key.hotkeyColor: Default.hotkeyColor,
            Key.hotkeyFindFile: Default.hotkeyFindFile,
            Key.hotkeyCenterWindow: Default.hotkeyCenterWindow,
            Key.annotationColor: Default.annotationColor,
            Key.annotationSize: AnnotationSize.medium.value,
            Key.annotationTextFont: TextFont.system.rawValue,
            Key.annotationTextBackground: false,
            Key.annotationRedactMode: RedactMode.solid.rawValue,
            Key.findFileEnabled: true,
            Key.findFileRoots: Default.findFileRoots,
            Key.findFileExclusions: ExclusionRules.defaultText,
            Key.findFileIncludeHidden: false,
            Key.monitorCPUVisible: true,
            Key.monitorMemoryVisible: true,
            Key.monitorNetworkVisible: true,
            Key.monitorNetworkPerSecond: false,
            Key.monitorNetworkAlert: false,
            Key.monitorNetworkThreshold: Default.monitorNetworkThreshold,
            Key.monitorNetworkThresholdUnit: NetworkRateUnit.megabytes.rawValue,
            Key.monitorCPUAlert: true,
            Key.monitorCPUThreshold: Default.monitorCPUThreshold,
            Key.monitorMemoryAlert: true,
            Key.monitorMemoryThreshold: Default.monitorMemoryThreshold,
            Key.gestureEnabled: true,
            Key.gestureBindings: [String](),
            Key.displayAutoRecovery: false,
            Key.updateAutoCheck: true,
            // AppKit 툴팁이 뜨기까지 기다리는 시간(ms). 시스템 기본(약 1초)보다 빨리 보이게 한다
            "NSInitialToolTipDelay": 300,
        ])
    }

    /// 저장 폴더 (~ 경로 확장)
    var saveFolder: URL {
        let path = defaults.string(forKey: Key.saveFolder) ?? Default.saveFolder
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// 저장 파일 이름 형식 ({date}·{time}·{app} 등 토큰)
    var fileNameTemplate: String {
        defaults.string(forKey: Key.fileNameTemplate) ?? FileNaming.defaultTemplate
    }

    var historyEnabled: Bool { defaults.bool(forKey: Key.historyEnabled) }
    var historyIndexing: Bool { defaults.bool(forKey: Key.historyIndexing) }
    var clipboardEnabled: Bool { defaults.bool(forKey: Key.clipboardEnabled) }
    var systemAlerts: Bool { defaults.bool(forKey: Key.systemAlerts) }
    var recordingCountdown: Int {
        let seconds = defaults.integer(forKey: Key.recordingCountdown)
        return [0, 3, 5, 10].contains(seconds) ? seconds : 3
    }

    var recordingRegionStyle: RecordingRegionStyle {
        RecordingRegionStyle(rawValue: defaults.string(forKey: Key.recordingRegionStyle) ?? "") ?? .dimBorder
    }

    /// 저장된 화질 값이 허용 목록에 없으면 기본값을 쓴다
    func recordingFormat(gif: Bool) -> RecordingFormat {
        let fps = defaults.integer(forKey: Key.recordingFrameRate)
        let edge = defaults.integer(forKey: Key.recordingMaxEdge)
        return RecordingFormat(
            gif: gif,
            fps: RecordingFormat.frameRates.contains(fps) ? fps : 30,
            maxEdge: RecordingFormat.maxEdges.contains(edge) ? edge : 3840,
            codec: RecordingCodec(rawValue: defaults.string(forKey: Key.recordingCodec) ?? "") ?? .h264
        )
    }

    var recordingSystemAudio: Bool { defaults.bool(forKey: Key.recordingSystemAudio) }
    var recordingMicrophone: Bool { defaults.bool(forKey: Key.recordingMicrophone) }
    var recordingClicks: Bool { defaults.bool(forKey: Key.recordingClicks) }
    var recordingKeys: Bool { defaults.bool(forKey: Key.recordingKeys) }
    var recordingCompletion: RecordingCompletion {
        RecordingCompletion(rawValue: defaults.string(forKey: Key.recordingCompletion) ?? "") ?? .preview
    }

    var afterCaptureCopy: Bool { defaults.bool(forKey: Key.afterCaptureCopy) }
    var afterCaptureSave: Bool { defaults.bool(forKey: Key.afterCaptureSave) }
    var afterCaptureOpenEditor: Bool { defaults.bool(forKey: Key.afterCaptureOpenEditor) }

    /// 텍스트 인식 결과의 줄바꿈을 공백으로 바꾼다
    var ocrJoinLines: Bool { defaults.bool(forKey: Key.ocrJoinLines) }

    /// 창 캡처에 창 그림자를 포함한다 (배경은 투명)
    var windowShadow: Bool { defaults.bool(forKey: Key.windowShadow) }

    /// mCapture 창을 화면 캡처·텍스트 인식·컬러 피커에 포함한다
    var includeAppWindows: Bool { defaults.bool(forKey: Key.includeAppWindows) }

    var escAction: EscAction {
        EscAction(rawValue: defaults.string(forKey: Key.escAction) ?? "") ?? .copy
    }

    /// 동작별 단축키. 저장된 문자열이 잘못됐으면 기본 단축키를 쓴다
    func hotkey(for action: HotKeyCenter.Action) -> HotKeySpec {
        let (key, fallback) = Self.hotkeyKeys(for: action)
        return HotKeySpec(string: defaults.string(forKey: key) ?? "") ?? HotKeySpec(string: fallback)!
    }

    func setHotkey(_ spec: HotKeySpec, for action: HotKeyCenter.Action) {
        defaults.set(spec.stringValue, forKey: Self.hotkeyKeys(for: action).key)
    }

    // 동작별 UserDefaults 키와 기본값
    private static func hotkeyKeys(for action: HotKeyCenter.Action) -> (key: String, fallback: String) {
        switch action {
        case .recapture: (Key.hotkeyRecapture, AppVariant.current.defaultHotkey(key: "2"))
        case .commandPalette: (Key.hotkeyCommandPalette, AppVariant.current.defaultHotkey(key: "k"))
        case .clipboardHistory: (Key.hotkeyClipboardHistory, AppVariant.current.defaultHotkey(key: "v"))
        case .recordArea: (Key.hotkeyRecordArea, AppVariant.current.defaultHotkey(key: "r"))
        case .stopRecording: (Key.hotkeyStopRecording, AppVariant.current.defaultHotkey(key: "s"))
        case .area: (Key.hotkeyArea, Default.hotkeyArea)
        case .fullscreen: (Key.hotkeyFullscreen, Default.hotkeyFullscreen)
        case .window: (Key.hotkeyWindow, Default.hotkeyWindow)
        case .ocr: (Key.hotkeyOcr, Default.hotkeyOcr)
        case .color: (Key.hotkeyColor, Default.hotkeyColor)
        case .findFile: (Key.hotkeyFindFile, Default.hotkeyFindFile)
        case .centerWindow: (Key.hotkeyCenterWindow, Default.hotkeyCenterWindow)
        }
    }

    var annotationColor: RGBAColor {
        get { RGBAColor(hex: defaults.string(forKey: Key.annotationColor) ?? "") ?? RGBAColor(hex: Default.annotationColor)! }
        set { defaults.set(newValue.hex, forKey: Key.annotationColor) }
    }

    /// 주석 크기 (1~20). 예전 버전이 저장한 "small"·"medium"·"large"도 읽는다
    var annotationSize: AnnotationSize {
        get {
            let stored = defaults.object(forKey: Key.annotationSize)
            if let value = stored as? Int { return AnnotationSize(value) }
            switch stored as? String {
            case "small": return .small
            case "large": return .large
            default: return .medium
            }
        }
        set { defaults.set(newValue.value, forKey: Key.annotationSize) }
    }

    var annotationTextFont: TextFont {
        get { TextFont(rawValue: defaults.string(forKey: Key.annotationTextFont) ?? "") ?? .system }
        set { defaults.set(newValue.rawValue, forKey: Key.annotationTextFont) }
    }

    var annotationTextBackground: Bool {
        get { defaults.bool(forKey: Key.annotationTextBackground) }
        set { defaults.set(newValue, forKey: Key.annotationTextBackground) }
    }

    /// 파일 찾기 인덱스를 앱 시작 때 만들고 변경을 감시한다
    var findFileEnabled: Bool { defaults.bool(forKey: Key.findFileEnabled) }

    /// 파일 찾기 검색 폴더 (~ 형태로 저장)
    var findFileRoots: [String] {
        get { defaults.stringArray(forKey: Key.findFileRoots) ?? Default.findFileRoots }
        set { defaults.set(newValue, forKey: Key.findFileRoots) }
    }

    /// 파일 찾기 제외 규칙 (한 줄에 하나)
    var findFileExclusions: String { defaults.string(forKey: Key.findFileExclusions) ?? ExclusionRules.defaultText }

    /// 이름이 .으로 시작하는 항목도 색인한다
    var findFileIncludeHidden: Bool { defaults.bool(forKey: Key.findFileIncludeHidden) }

    /// 처음 인덱스를 만들 때 한 번만 안내 토스트를 띄웠는지
    var findFileFirstScanNotified: Bool {
        get { defaults.bool(forKey: Key.findFileFirstScanNotified) }
        set { defaults.set(newValue, forKey: Key.findFileFirstScanNotified) }
    }

    /// 메뉴바에 CPU 사용률 항목을 보인다
    var monitorCPUVisible: Bool {
        get { defaults.bool(forKey: Key.monitorCPUVisible) }
        set { defaults.set(newValue, forKey: Key.monitorCPUVisible) }
    }

    /// 메뉴바에 네트워크 속도 항목을 보인다
    var monitorNetworkVisible: Bool {
        get { defaults.bool(forKey: Key.monitorNetworkVisible) }
        set { defaults.set(newValue, forKey: Key.monitorNetworkVisible) }
    }

    var monitorMemoryVisible: Bool {
        get { defaults.bool(forKey: Key.monitorMemoryVisible) }
        set { defaults.set(newValue, forKey: Key.monitorMemoryVisible) }
    }

    var monitorNetworkPerSecond: Bool { defaults.bool(forKey: Key.monitorNetworkPerSecond) }

    var monitorNetworkThreshold: NetworkThreshold {
        NetworkThreshold(enabled: defaults.bool(forKey: Key.monitorNetworkAlert),
                         amount: defaults.integer(forKey: Key.monitorNetworkThreshold),
                         unit: NetworkRateUnit(rawValue: defaults.string(forKey: Key.monitorNetworkThresholdUnit) ?? "") ?? .megabytes)
    }

    /// CPU 사용률 임계값 (넘으면 메뉴바 글자가 빨간색)
    var monitorCPUThreshold: MonitorThreshold {
        MonitorThreshold(enabled: defaults.bool(forKey: Key.monitorCPUAlert), percent: defaults.integer(forKey: Key.monitorCPUThreshold))
    }

    /// 메모리 압력 임계값
    var monitorMemoryThreshold: MonitorThreshold {
        MonitorThreshold(enabled: defaults.bool(forKey: Key.monitorMemoryAlert), percent: defaults.integer(forKey: Key.monitorMemoryThreshold))
    }

    /// 매직마우스 제스처로 동작을 실행한다
    var gestureEnabled: Bool {
        get { defaults.bool(forKey: Key.gestureEnabled) }
        set { defaults.set(newValue, forKey: Key.gestureEnabled) }
    }

    /// 제스처 바인딩. 한 줄 문자열("[#]조건=동작") 배열로 저장하고 읽을 수 없는 줄은 버린다
    var gestureBindings: [GestureBinding] {
        get { GestureBindingList.decode(defaults.stringArray(forKey: Key.gestureBindings) ?? []).bindings }
        set { defaults.set(GestureBindingList.encode(newValue), forKey: Key.gestureBindings) }
    }

    /// 인식 실패한 외부 디스플레이가 연결되면 자동으로 복구한다 (F36).
    /// 비공개 함수를 앱이 스스로 부르게 되는 설정이라 기본은 꺼 둔다
    var displayAutoRecovery: Bool {
        get { defaults.bool(forKey: Key.displayAutoRecovery) }
        set { defaults.set(newValue, forKey: Key.displayAutoRecovery) }
    }

    /// 새 버전을 주기적으로 확인해 받아 둔다. 업데이터가 켜진 공식 빌드에서만 뜻이 있다
    var updateAutoCheck: Bool { defaults.bool(forKey: Key.updateAutoCheck) }

    /// 가리기 도구 방식. 이전 선택이 없으면 불투명 단색을 사용한다
    var annotationRedactMode: RedactMode {
        get { RedactMode(rawValue: defaults.string(forKey: Key.annotationRedactMode) ?? "") ?? .solid }
        set { defaults.set(newValue.rawValue, forKey: Key.annotationRedactMode) }
    }
}
