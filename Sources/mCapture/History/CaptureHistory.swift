import AppKit
import Combine
import ImageIO
import MCaptureCore
import SwiftUI

/// 저장이 확정된 경로만 기록한다. 색인 오류가 파일 저장의 성공 여부를 바꾸지 않는다.
@MainActor
final class CaptureHistory: ObservableObject {
    static let shared = CaptureHistory()
    @Published private(set) var entries = [CaptureEntry]()
    @Published private(set) var failures = Set<Int64>()
    @Published private(set) var indexing = false
    @Published private(set) var storageError = false

    private var database: CaptureStore?
    private var pending = [(URL, Date)]()
    private var worker: Task<Void, Never>?
    private var window: NSWindow?

    /// 개발 앱과 배포 앱의 기록 파일을 분리한다.
    private func store() throws -> CaptureStore {
        if let database { return database }
        let folder = URL.applicationSupportDirectory.appending(path: AppVariant.current.bundleIdentifier)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = try CaptureStore(path: folder.appending(path: "captures.sqlite").path)
        database = store
        return store
    }

    /// 저장 직후 같은 경로의 인식 결과를 폐기하고 새 순번을 발급한다.
    func record(_ url: URL) {
        guard Preferences.shared.historyEnabled else { return }
        pending.removeAll { $0.0 == url }
        pending.append((url, Date()))
        if pending.count > 100 { pending.removeFirst() }
        update { _ in }
    }

    /// 설정 변경 및 앱 시작 시 남은 인식 작업을 복구한다.
    func settingsChanged() {
        indexing = Preferences.shared.historyEnabled && Preferences.shared.historyIndexing
        if !indexing {
            worker?.cancel()
            worker = nil
            failures.removeAll()
        }
        update { _ in }
    }

    /// 기록 제거는 원본 파일을 건드리지 않는다.
    func remove(_ selected: [CaptureEntry]) {
        update { store in
            for entry in selected { try store.remove(entry) }
        }
    }

    func clear() {
        pending.removeAll()
        update { try $0.clear() }
    }

    /// 디스크 오류 또는 인식 실패는 사용자 요청으로 다시 시도한다.
    func retry() {
        failures.removeAll()
        refresh()
    }

    /// 패널을 다시 열면 지워진 파일을 빼고 외부 수정본을 재인식한다. 폴더째 보이지 않는 기록은 남겨 둔다.
    private func refresh() {
        update { store in
            for entry in try store.entries() {
                do {
                    if try CaptureEntry.stamp(entry.url) != entry.stamp {
                        try store.record(entry.url, saved: entry.saved)
                    }
                } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                    if CaptureEntry.isDeleted(entry.url) { try store.remove(entry) }
                    else { failures.insert(entry.id) }
                } catch CocoaError.fileReadNoPermission {
                    failures.insert(entry.id)
                }
            }
        }
    }

    /// 신규 기록 반영에 실패하면 메모리에 경로만 남기고 이전 OCR은 노출하지 않는다.
    private func update(_ change: (CaptureStore) throws -> Void) {
        do {
            let store = try store()
            // 비활성화 시 DB가 잠겼더라도 다음 갱신에서 이전 인식 내용을 다시 지운다.
            if !indexing { try store.clearText() }
            while let (url, saved) = pending.first {
                do {
                    try store.record(url, saved: saved)
                } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                    // 재시도 전에 이미 삭제된 파일은 건너뛴다.
                }
                pending.removeFirst()
            }
            try change(store)
            entries = try store.entries()
            failures.formIntersection(entries.map(\.id))
            storageError = false
            startIndexing()
        } catch {
            entries.removeAll()
            storageError = true
            Log.app.error("캡처 기록 갱신 실패: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// 한 번에 한 이미지만 메인 스레드 밖에서 읽고, 삭제·교체된 행에는 결과를 쓰지 않는다.
    private func startIndexing() {
        guard indexing, worker == nil else { return }
        worker = Task {
            while !Task.isCancelled, let entry = entries.first(where: { $0.text == nil && !failures.contains($0.id) }) {
                do {
                    let text = try await Self.recognize(entry.url)
                    guard !Task.isCancelled else { return }
                    guard entries.contains(where: { $0.id == entry.id }) else { continue }
                    try store().finish(entry, text: text)
                    update { _ in }
                } catch {
                    guard !Task.isCancelled else { return }
                    if entries.contains(where: { $0.id == entry.id }) { failures.insert(entry.id) }
                }
            }
            worker = nil
        }
    }

    nonisolated private static func recognize(_ url: URL) async throws -> String {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileReadCorruptFile) }
        let result = try await TextRecognizer.recognize(SendableImage(image))
        return (result.lines + result.barcodes).joined(separator: "\n")
    }

    /// 창을 재사용하되 새로 열 때마다 경로와 외부 변경을 확인한다.
    func show(exporter: Exporter, open: @escaping (URL) -> Void, compare: @escaping ([URL]) -> Void,
              pin: @escaping (CaptureDocument) -> Void) {
        refresh()
        if window == nil {
            let view = CaptureHistoryView(history: self, exporter: exporter, open: open, compare: compare, pin: pin)
            window = HistoryWindow.make("캡처 히스토리", content: view, size: NSSize(width: 760, height: 510))
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

/// 검색창을 포함한 기록 목록을 일반 창으로 열어 ⌘W와 창 크기 변경을 지원한다.
@MainActor
enum HistoryWindow {
    static func make(_ title: String, content: some View, size: NSSize) -> NSWindow {
        let host = NSHostingController(rootView: content)
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.title = title
        window.isReleasedWhenClosed = false
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.contentMinSize = NSSize(width: size.width, height: 320)
        window.setContentSize(size)
        window.center(on: nil)
        return window
    }
}

/// 읽어 온 썸네일. Command Line Tools에는 @State 매크로 플러그인이 없어 ObservableObject로 둔다
@MainActor
private final class HistoryThumbnailState: ObservableObject {
    @Published var image: NSImage?
}

/// 원본 이미지를 목록에 누적하지 않고 표시 크기에 맞는 썸네일만 만든다.
struct HistoryThumbnail: View {
    let source: Source
    @StateObject private var state = HistoryThumbnailState()

    enum Source: Sendable {
        case file(URL)
        case memory(Data)
    }

    var body: some View {
        Group {
            if let image = state.image { Image(nsImage: image).resizable().scaledToFit() }
            else { Image(systemName: "photo").foregroundStyle(.secondary) }
        }
        .frame(width: 84, height: 52)
        .task {
            let thumbnail = await Self.thumbnail(source)
            if !Task.isCancelled, let thumbnail {
                state.image = NSImage(cgImage: thumbnail.cgImage, size: .zero)
            }
        }
    }

    nonisolated private static func thumbnail(_ source: Source) async -> SendableImage? {
        let input = switch source {
        case .file(let url): CGImageSourceCreateWithURL(url as CFURL, nil)
        case .memory(let data): CGImageSourceCreateWithData(data as CFData, nil)
        }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceThumbnailMaxPixelSize: 168] as CFDictionary
        guard let input, !Task.isCancelled else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(input, 0, options).map(SendableImage.init)
    }
}

/// 기록 목록의 검색어·선택·삭제 확인 상태. Command Line Tools에는 @State 매크로 플러그인이 없어 ObservableObject로 둔다
@MainActor
private final class CaptureHistoryState: ObservableObject {
    @Published var query = ""
    @Published var selection = Set<Int64>()
    @Published var confirming = false
}

private struct CaptureHistoryView: View {
    @ObservedObject var history: CaptureHistory
    let exporter: Exporter
    let open: (URL) -> Void
    let compare: ([URL]) -> Void
    let pin: (CaptureDocument) -> Void
    @StateObject private var state = CaptureHistoryState()

    private var results: [CaptureEntry] { history.entries.filter { $0.matches(state.query) } }
    private var selected: [CaptureEntry] { results.filter { state.selection.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField(history.indexing ? "파일명 또는 이미지 속 텍스트 검색" : "파일명 검색", text: $state.query)
                .textFieldStyle(.roundedBorder)
            List(results, selection: $state.selection) { entry in
                HStack {
                    HistoryThumbnail(source: .file(entry.url))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.url.lastPathComponent).lineLimit(1)
                        Text(entry.saved.formatted()).foregroundStyle(.secondary).font(.caption)
                        if history.indexing {
                            Text(entry.text ?? (history.failures.contains(entry.id) ? "인식 실패" : "인식 대기 중…"))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .help(entry.url.path)
            }
            .overlay {
                if results.isEmpty {
                    Text(history.storageError ? "기록을 읽지 못했습니다." :
                         (state.query.isEmpty ? "저장한 이미지가 없습니다." : "검색 결과가 없습니다."))
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Group {
                    Button("열기") { if let item = selected.first { open(item.url) } }
                    Button("복사") { load { image in
                        Task {
                            await exporter.export(image.image, scale: image.scale, copy: true, save: false,
                                                  overwriting: nil, screen: nil)
                        }
                    } }
                    Button("핀") { load { pin(CaptureDocument(image: $0.image, scale: $0.scale)) } }
                }
                .disabled(selected.count != 1)
                Button("두 이미지 비교") { compare(selected.reversed().map(\.url)) }.disabled(selected.count != 2)
                Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting(selected.map(\.url)) }
                    .disabled(selected.isEmpty)
                Spacer()
                Button("기록 제거") { history.remove(selected) }.disabled(selected.isEmpty)
                Button("전체 지우기…") { state.confirming = true }.disabled(history.entries.isEmpty && !history.storageError)
            }
            HStack {
                Text("최근 100개 · ⌘클릭으로 여러 개 선택 · 기록을 지워도 원본 파일은 유지됩니다.")
                    .foregroundStyle(.secondary).font(.caption)
                Spacer()
                if history.storageError || !history.failures.isEmpty {
                    Button("실패 항목 재시도") { history.retry() }
                }
            }
        }
        .padding()
        .alert("전체 기록과 인식한 내용을 지울까요?", isPresented: $state.confirming) {
            Button("취소", role: .cancel) {}
            Button("전체 지우기", role: .destructive) { history.clear() }
        }
    }

    /// 작업 직전에 원본을 다시 읽는다.
    private func load(_ action: (LoadedImage) -> Void) {
        guard let item = selected.first, let image = ImageLoader.load(url: item.url) else {
            ToastPanel.show("이미지를 읽을 수 없습니다.", systemImage: "exclamationmark.triangle")
            return
        }
        action(image)
    }
}
