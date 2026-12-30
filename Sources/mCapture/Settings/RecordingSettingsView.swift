import SwiftUI

/// 녹화 탭: 화면 녹화의 시작·화질·소리·입력 표시·완료 후 동작과 녹화 단축키
struct RecordingSettingsView: View {
    @ObservedObject var model: SettingsModel
    @AppStorage(Preferences.Key.recordingCountdown) private var countdown = 3
    @AppStorage(Preferences.Key.recordingRegionStyle) private var regionStyle = RecordingRegionStyle.dimBorder.rawValue
    @AppStorage(Preferences.Key.recordingFrameRate) private var frameRate = 30
    @AppStorage(Preferences.Key.recordingMaxEdge) private var maxEdge = 3840
    @AppStorage(Preferences.Key.recordingCodec) private var codec = RecordingCodec.h264.rawValue
    @AppStorage(Preferences.Key.recordingSystemAudio) private var systemAudio = false
    @AppStorage(Preferences.Key.recordingMicrophone) private var microphone = false
    @AppStorage(Preferences.Key.recordingClicks) private var showsClicks = false
    @AppStorage(Preferences.Key.recordingKeys) private var showsKeys = false
    @AppStorage(Preferences.Key.recordingCompletion) private var completion = RecordingCompletion.preview.rawValue

    var body: some View {
        Form {
            Section("시작") {
                Picker("녹화 시작 전 대기", selection: $countdown) {
                    ForEach([0, 3, 5, 10], id: \.self) { Text($0 == 0 ? "즉시" : "\($0)초").tag($0) }
                }
                Picker("녹화 영역 표시", selection: $regionStyle) {
                    ForEach(RecordingRegionStyle.allCases) { Text($0.title).tag($0.rawValue) }
                }
                Text("표시와 컨트롤 바는 녹화 결과에 담기지 않습니다. 전체 화면 녹화는 다른 모니터만 어둡게 합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("화질과 소리") {
                Picker("프레임 속도", selection: $frameRate) {
                    ForEach(RecordingFormat.frameRates, id: \.self) { Text("\($0)fps").tag($0) }
                }
                Picker("최대 해상도 (긴 변)", selection: $maxEdge) {
                    ForEach(RecordingFormat.maxEdges, id: \.self) { Text(verbatim: "\($0)px").tag($0) }
                }
                Picker("코덱", selection: $codec) {
                    ForEach(RecordingCodec.allCases) { Text($0.title).tag($0.rawValue) }
                }
                Toggle("시스템 소리 녹음", isOn: $systemAudio)
                Toggle("마이크 녹음", isOn: $microphone)
                Text("화질과 소리는 MP4에만 적용됩니다. GIF는 10fps, 긴 변 1280px, 최대 30초입니다. 시스템 소리에 mCapture의 소리는 담기지 않습니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("입력 표시") {
                Toggle("마우스 클릭 강조", isOn: $showsClicks)
                Toggle("키 입력 표시", isOn: $showsKeys)
                Text("⌘·⌃·⌥ 조합과 Return·화살표 같은 특수 키만 표시하고, 일반 글자와 숫자는 표시하지 않습니다.")
                    .font(.caption).foregroundStyle(.secondary)
                if showsKeys && !model.accessibilityGranted {
                    LabeledContent("\(AccessibilityPermission.settingsItemName) 권한이 없어 키 입력이 표시되지 않습니다") {
                        Button("시스템 설정 열기") { AccessibilityPermission.request() }
                    }
                }
            }

            Section("완료 후") {
                Picker("녹화 완료 후", selection: $completion) {
                    ForEach(RecordingCompletion.allCases) { Text($0.title).tag($0.rawValue) }
                }
                Text("저장 폴더와 파일 이름은 캡처 탭의 설정을 따릅니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            HotKeySettingsSection(model: model, actions: [.recordArea, .stopRecording])
        }
        .formStyle(.grouped)
        .frame(width: SettingsTab.contentWidth)
    }
}
