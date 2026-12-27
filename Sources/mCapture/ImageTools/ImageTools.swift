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

    @State var inputs: [ImageInput]
    let comparison: Bool
    let exporter: Exporter
    let open: (CGImage) -> Void
    @State private var mode: Mode = .pair
    @State private var split = 0.5
    @State private var tolerance = 0.0
    @State private var vertical = true
    @State private var alignment: ImageComposition.Alignment = .start
    @State private var spacing = 0
    @State private var transparent = true
    @State private var background = Color.white
    @State private var completed: CompositionRequest?
    @State private var result: CGImage?
    @State private var saving = false

    private var request: CompositionRequest {
        let view: ImageComposition.Comparison = switch mode {
        case .pair: .sideBySide
        case .slider: .slider(split)
        case .diff: .difference(UInt8(tolerance))
        }
        let color = NSColor(background).usingColorSpace(.sRGB) ?? .white
        let fill = RGBAColor(red: color.redComponent, green: color.greenComponent, blue: color.blueComponent)
        return CompositionRequest(images: inputs.map(\.image), comparison: comparison ? view : nil,
                                  vertical: vertical, alignment: alignment, spacing: spacing,
                                  background: transparent ? nil : fill)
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
                    if let result {
                        Image(decorative: result, scale: 1).resizable().scaledToFit()
                    } else if completed == current {
                        ContentUnavailableView("이미지 생성 실패", systemImage: "photo",
                                               description: Text("이미지 크기와 메모리를 확인하세요. 결과는 최대 1억 픽셀입니다."))
                    }
                    if completed != current {
                        ProgressView().controlSize(.small).padding(8).background(.regularMaterial, in: Capsule())
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
                .background(.quaternary)
                HStack {
                    if let result { Text("\(result.width) × \(result.height) px").foregroundStyle(.secondary) }
                    Spacer()
                    Button("PNG 저장") { save() }.disabled(saving)
                    Button("편집기에서 열기") { if let result { open(result) } }.keyboardShortcut(.defaultAction)
                }
                .disabled(completed != current || result == nil)
                .padding([.horizontal, .bottom])
            }
        }
        .frame(minWidth: 700, minHeight: 460)
        .task(id: current) {
            do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
            let output = await current.render()
            guard !Task.isCancelled else { return }
            result = output?.cgImage
            completed = current
        }
    }

    private var inputList: some View {
        List(inputs.indices, id: \.self) { index in
            let item = inputs[index]
            HStack {
                Image(decorative: item.image.cgImage, scale: 1).resizable().scaledToFit().frame(width: 36, height: 36)
                VStack(alignment: .leading) {
                    Text(comparison ? (index == 0 ? "원본" : "변경") : "\(index + 1)")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                }
                Spacer()
                Button("위로", systemImage: "chevron.up") { inputs.swapAt(index, index - 1) }.disabled(index == 0)
                Button("아래로", systemImage: "chevron.down") { inputs.swapAt(index, index + 1) }
                    .disabled(index == inputs.count - 1)
            }
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
    }

    @ViewBuilder private var compareControls: some View {
        Picker("보기", selection: $mode) {
            ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
        }.labelsHidden().pickerStyle(.segmented)
        switch mode {
        case .pair: Text("왼쪽 원본 · 오른쪽 변경").foregroundStyle(.secondary)
        case .slider:
            Slider(value: $split, in: 0...1) { Text("경계 \(Int(split * 100))%") }
        case .diff:
            Text("허용치 \(Int(tolerance)) 초과 시 분홍색 표시")
            Slider(value: $tolerance, in: 0...255, step: 1).accessibilityLabel("픽셀 차이 허용치")
        }
    }

    @ViewBuilder private var stitchControls: some View {
        Picker("방향", selection: $vertical) {
            Text("세로").tag(true)
            Text("가로").tag(false)
        }.pickerStyle(.segmented)
        Picker("정렬", selection: $alignment) {
            Text(vertical ? "왼쪽" : "위").tag(ImageComposition.Alignment.start)
            Text("가운데").tag(ImageComposition.Alignment.center)
            Text(vertical ? "오른쪽" : "아래").tag(ImageComposition.Alignment.end)
        }.pickerStyle(.segmented)
        Stepper("간격 \(spacing) px", value: $spacing, in: 0...1024)
        HStack {
            Toggle("투명 배경", isOn: $transparent)
            Spacer()
            ColorPicker("배경색", selection: $background, supportsOpacity: false).disabled(transparent)
        }
    }

    /// 일반 캡처와 동일하게 저장 성공 후에만 히스토리에 남긴다.
    private func save() {
        guard let result else { return }
        saving = true
        Task {
            await exporter.export(result, scale: 1, copy: false, save: true, overwriting: nil, screen: nil)
            saving = false
        }
    }
}
