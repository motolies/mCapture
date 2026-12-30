import Combine
import MCaptureCore
import SwiftUI
import UniformTypeIdentifiers

/// 히스토리와 파일 열기 패널이 같은 편집 도구로 진입한다.
@MainActor
final class ImageTools: NSObject, NSWindowDelegate {
    private let exporter: Exporter
    private let open: (CGImage) -> Void
    private var windows: [NSWindow] = []

    init(exporter: Exporter, open: @escaping (CGImage) -> Void) {
        self.exporter = exporter
        self.open = open
    }

    func stitch() { present(urls: [], comparison: false) }

    func compare(urls: [URL]) { present(urls: urls, comparison: true) }

    /// 읽을 수 없는 파일은 누락시키지 않고 파일명을 알린다.
    private func present(urls: [URL], comparison: Bool) {
        NSApp.activate()
        var files = urls
        if files.isEmpty {
            let panel = NSOpenPanel()
            panel.title = comparison ? "비교할 이미지 두 개 선택" : "이어붙일 이미지 두 개 이상 선택"
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = true
            guard panel.runModal() == .OK else { return }
            files = panel.urls
        }
        guard comparison ? files.count == 2 : files.count >= 2 else {
            ToastPanel.show(comparison ? "이미지 두 개를 선택하세요" : "이미지 두 개 이상을 선택하세요",
                            systemImage: "photo.stack", tint: .orange)
            return
        }
        var inputs = [ImageInput]()
        for file in files {
            guard let image = ImageLoader.load(url: file)?.image else {
                ToastPanel.show("이미지를 열 수 없습니다 · \(file.lastPathComponent)", systemImage: "photo", tint: .orange)
                return
            }
            inputs.append(ImageInput(name: file.lastPathComponent, image: SendableImage(image)))
        }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 570),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = comparison ? "이미지 비교" : "이미지 이어붙이기"
        window.delegate = self
        window.contentView = NSHostingView(rootView: CompositionView(
            inputs: inputs, comparison: comparison, exporter: exporter, open: open
        ))
        windows.append(window)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        windows.removeAll { $0 === window }
    }
}

private struct ImageInput {
    let name: String
    let image: SendableImage
}

/// 설정이 바뀌면 오래된 렌더링을 취소하고 현재 요청의 결과만 내보낸다.
private struct CompositionRequest: Equatable, Sendable {
    let images: [SendableImage]
    let comparison: ImageComposition.Comparison?
    let vertical: Bool
    let alignment: ImageComposition.Alignment
    let spacing: Int
    let background: RGBAColor?

    /// 픽셀 합성과 비교는 메인 액터 밖에서 실행한다.
    func render() async -> SendableImage? {
        let sources = images.map(\.cgImage)
        if let comparison {
            return ImageComposition.compare(sources[0], sources[1], mode: comparison).map(SendableImage.init)
        }
        return ImageComposition.stitch(sources, vertical: vertical, alignment: alignment,
                                       spacing: spacing, background: background).map(SendableImage.init)
    }
}

private struct CompositionView: View {
    private enum Mode: String, CaseIterable {
        case pair = "좌우 보기", slider = "슬라이더", diff = "차이 강조"
    }

    /// 합성 창의 입력 순서와 조절값. Command Line Tools에는 @State 매크로 플러그인이 없어 ObservableObject로 둔다
    @MainActor
    private final class Model: ObservableObject {
        @Published var inputs: [ImageInput]
        @Published var mode: Mode = .pair
        @Published var split = 0.5
        @Published var tolerance = 0.0
        @Published var vertical = true
        @Published var alignment: ImageComposition.Alignment = .start
        @Published var spacing = 0
        @Published var transparent = true
        @Published var background = Color.white
        @Published var completed: CompositionRequest?
        @Published var result: CGImage?
        @Published var saving = false

        init(inputs: [ImageInput]) { self.inputs = inputs }
    }

    @StateObject private var state: Model
    let comparison: Bool
    let exporter: Exporter
    let open: (CGImage) -> Void

    /// 처음 받은 이미지 목록만 상태의 초기값으로 쓴다.
    init(inputs: [ImageInput], comparison: Bool, exporter: Exporter, open: @escaping (CGImage) -> Void) {
        _state = StateObject(wrappedValue: Model(inputs: inputs))
        self.comparison = comparison
        self.exporter = exporter
        self.open = open
    }

    private var request: CompositionRequest {
        let view: ImageComposition.Comparison = switch state.mode {
        case .pair: .sideBySide
        case .slider: .slider(state.split)
        case .diff: .difference(UInt8(state.tolerance))
        }
        let color = NSColor(state.background).usingColorSpace(.sRGB) ?? .white
        let fill = RGBAColor(red: color.redComponent, green: color.greenComponent, blue: color.blueComponent)
        return CompositionRequest(images: state.inputs.map(\.image), comparison: comparison ? view : nil,
                                  vertical: state.vertical, alignment: state.alignment, spacing: state.spacing,
                                  background: state.transparent ? nil : fill)
    }

    var body: some View {
        let current = request
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text(comparison ? "원본과 변경 이미지" : "이미지 순서").font(.headline)
                inputList
                if comparison { compareControls } else { stitchControls }
            }
            .frame(width: 248)
            .padding()
            Divider()
            VStack {
                ZStack {
                    if let result = state.result {
                        Image(decorative: result, scale: 1).resizable().scaledToFit()
                    } else if state.completed == current {
                        ContentUnavailableView("이미지 생성 실패", systemImage: "photo",
                                               description: Text("이미지 크기와 메모리를 확인하세요. 결과는 최대 1억 픽셀입니다."))
                    }
                    if state.completed != current {
                        ProgressView().controlSize(.small).padding(8).background(.regularMaterial, in: Capsule())
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
                .background(.quaternary)
                HStack {
                    if let result = state.result { Text("\(result.width) × \(result.height) px").foregroundStyle(.secondary) }
                    Spacer()
                    Button("PNG 저장") { save() }.disabled(state.saving)
                    Button("편집기에서 열기") { if let result = state.result { open(result) } }.keyboardShortcut(.defaultAction)
                }
                .disabled(state.completed != current || state.result == nil)
                .padding([.horizontal, .bottom])
            }
        }
        .frame(minWidth: 700, minHeight: 460)
        .task(id: current) {
            do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
            let output = await current.render()
            guard !Task.isCancelled else { return }
            state.result = output?.cgImage
            state.completed = current
        }
    }

    private var inputList: some View {
        List(state.inputs.indices, id: \.self) { index in
            let item = state.inputs[index]
            HStack {
                Image(decorative: item.image.cgImage, scale: 1).resizable().scaledToFit().frame(width: 36, height: 36)
                VStack(alignment: .leading) {
                    Text(comparison ? (index == 0 ? "원본" : "변경") : "\(index + 1)")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                }
                Spacer()
                Button("위로", systemImage: "chevron.up") { state.inputs.swapAt(index, index - 1) }.disabled(index == 0)
                Button("아래로", systemImage: "chevron.down") { state.inputs.swapAt(index, index + 1) }
                    .disabled(index == state.inputs.count - 1)
            }
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
    }

    @ViewBuilder private var compareControls: some View {
        Picker("보기", selection: $state.mode) {
            ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
        }.labelsHidden().pickerStyle(.segmented)
        switch state.mode {
        case .pair: Text("왼쪽 원본 · 오른쪽 변경").foregroundStyle(.secondary)
        case .slider:
            Slider(value: $state.split, in: 0...1) { Text("경계 \(Int(state.split * 100))%") }
        case .diff:
            Text("허용치 \(Int(state.tolerance)) 초과 시 분홍색 표시")
            Slider(value: $state.tolerance, in: 0...255, step: 1).accessibilityLabel("픽셀 차이 허용치")
        }
    }

    @ViewBuilder private var stitchControls: some View {
        Picker("방향", selection: $state.vertical) {
            Text("세로").tag(true)
            Text("가로").tag(false)
        }.pickerStyle(.segmented)
        Picker("정렬", selection: $state.alignment) {
            Text(state.vertical ? "왼쪽" : "위").tag(ImageComposition.Alignment.start)
            Text("가운데").tag(ImageComposition.Alignment.center)
            Text(state.vertical ? "오른쪽" : "아래").tag(ImageComposition.Alignment.end)
        }.pickerStyle(.segmented)
        Stepper("간격 \(state.spacing) px", value: $state.spacing, in: 0...1024)
        HStack {
            Toggle("투명 배경", isOn: $state.transparent)
            Spacer()
            ColorPicker("배경색", selection: $state.background, supportsOpacity: false).disabled(state.transparent)
        }
    }

    /// 일반 캡처와 동일하게 저장 성공 후에만 히스토리에 남긴다.
    private func save() {
        guard let result = state.result else { return }
        state.saving = true
        Task {
            await exporter.export(result, scale: 1, copy: false, save: true, overwriting: nil, screen: nil)
            state.saving = false
        }
    }
}
