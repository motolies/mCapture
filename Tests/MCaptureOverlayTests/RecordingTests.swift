import AppKit
import AVFoundation
import ImageIO
import Testing
@testable import mCapture

struct RecordingTests {
    /// 메뉴바와 컨트롤 바에 보이는 단계별 문자열을 확인한다.
    @Test func statusLabels() {
        #expect(RecordingStatus.preparing.label == "준비 중")
        #expect(RecordingStatus.countdown(3).label == "3초 후")
        #expect(RecordingStatus.recording(elapsed: 0, remaining: nil).label == "00:00")
        #expect(RecordingStatus.recording(elapsed: 754, remaining: nil).label == "12:34")
        #expect(RecordingStatus.recording(elapsed: 6005, remaining: nil).label == "100:05")
        #expect(RecordingStatus.recording(elapsed: 21, remaining: 9).label == "00:09 남음")
        #expect(RecordingStatus.finishing(cancelled: false).label == "저장 중")
        #expect(RecordingStatus.finishing(cancelled: true).label == "취소 중")
    }

    /// 앱을 제외할 때는 찍혀야 하는 창만 되살리고, 앱을 포함할 때는 찍히면 안 되는 창만 뺀다.
    @Test func filterPlan() {
        #expect(RecordingFilterPlan(includeAppWindows: false, hidden: [1, 2], shown: [3]) == .excludingApp(excepting: [3]))
        #expect(RecordingFilterPlan(includeAppWindows: true, hidden: [1, 2], shown: [3]) == .excludingWindows([1, 2]))
    }

    /// 녹화 중 다시 부르면 새 녹화를 시작하지 않고, 시작 전이면 취소로 끝난다.
    @Test @MainActor func toggles() async throws {
        guard NSScreen.underMouse != nil else { return }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(10, forKey: Preferences.Key.recordingCountdown)
        defaults.set(RecordingRegionStyle.none.rawValue, forKey: Preferences.Key.recordingRegionStyle)
        let preferences = Preferences(defaults: defaults)
        var requests = 0
        let coordinator = CaptureCoordinator(preferences: preferences, exporter: Exporter(preferences: preferences)) {
            requests += 1
            return true
        }
        var statuses: [RecordingStatus?] = []
        coordinator.recordingStatus = { statuses.append($0) }
        coordinator.record(gif: false, fullscreen: true)
        for _ in 0..<200 where statuses.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(coordinator.hasRecording)
        coordinator.record(gif: true, fullscreen: false)
        for _ in 0..<200 where coordinator.isCapturing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!coordinator.isCapturing && !coordinator.hasRecording)
        #expect(requests == 1)
        #expect(statuses == [.preparing, .countdown(10), nil])
    }

    /// 긴 변의 상한과 H.264 인코딩에 필요한 짝수 크기를 확인한다.
    @Test func formatLimits() {
        let movie = RecordingFormat(gif: false)
        let gif = RecordingFormat(gif: true)
        let size = CGSize(width: 6000, height: 3000)
        #expect(movie.dimensions(pixels: size) == (3840, 1920))
        #expect(gif.dimensions(pixels: size) == (1280, 640))
        #expect(movie.fps == 30)
        #expect(gif.fps == 10)
        #expect(RecordingFormat.gifTimes(seconds: 0).isEmpty)
        #expect(RecordingFormat.gifTimes(seconds: 0.21).map(\.seconds) == [0, 0.1, 0.2])
        #expect(RecordingFormat.gifTimes(seconds: 34).count == 300)
        #expect(throws: RecordingError.self) { try RecordingFiles.checkSpace(available: 1024) }
    }

    /// 고르지 않은 쪽은 영상의 처음·끝으로 보고, 빈 구간이나 전체 구간은 자르지 않는다.
    @Test func trimRange() {
        func time(_ tenths: Int64) -> CMTime { CMTime(value: tenths, timescale: 10) }
        let full = time(20)
        #expect(RecordingTrim.range(start: time(5), end: time(12), duration: full) == CMTimeRange(start: time(5), end: time(12)))
        #expect(RecordingTrim.range(start: .invalid, end: time(12), duration: full) == CMTimeRange(start: .zero, end: time(12)))
        #expect(RecordingTrim.range(start: time(5), end: .invalid, duration: full) == CMTimeRange(start: time(5), end: full))
        #expect(RecordingTrim.range(start: time(-5), end: time(99), duration: full) == nil)
        #expect(RecordingTrim.range(start: .invalid, end: .invalid, duration: full) == nil)
        #expect(RecordingTrim.range(start: time(12), end: time(5), duration: full) == nil)
        #expect(RecordingTrim.range(start: time(5), end: time(12), duration: .indefinite) == nil)
    }

    /// 자른 결과의 길이와 이름, 원본 보존, 임시 파일 정리를 확인한다.
    @Test func trims() async throws {
        let files = try fixture()
        defer { try? FileManager.default.removeItem(at: files.folder) }
        let source = files.folder.appendingPathComponent("test.mp4")
        try await createMovie(at: source, frames: 20)
        let original = try Data(contentsOf: source)
        let range = CMTimeRange(start: CMTime(value: 5, timescale: 10), end: CMTime(value: 12, timescale: 10))
        let first = try await RecordingTrim.export(source, range: range)
        let second = try await RecordingTrim.export(source, range: range)
        #expect([first, second].map(\.lastPathComponent) == ["test-trim.mp4", "test-trim_2.mp4"])
        let duration = try await AVURLAsset(url: first).load(.duration).seconds
        #expect(abs(duration - 0.7) < 0.05)
        #expect(try Data(contentsOf: source) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.folder.path).sorted()
            == ["test-trim.mp4", "test-trim_2.mp4", "test.mp4"])
    }

    /// 영상이 아닌 파일은 자르지 못하고 흔적도 남기지 않는다.
    @Test func trimFailure() async throws {
        let files = try fixture()
        defer { try? FileManager.default.removeItem(at: files.folder) }
        let source = files.folder.appendingPathComponent("broken.mp4")
        try Data([1, 2, 3]).write(to: source)
        await #expect(throws: (any Error).self) {
            try await RecordingTrim.export(source, range: CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 10)))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.folder.path) == ["broken.mp4"])
    }

    /// 창을 닫으면 닫힘을 한 번 알리고 창 제어 객체를 놓아준다.
    @Test(arguments: ["mp4", "gif"]) @MainActor func previewLifecycle(ext: String) async throws {
        _ = NSApplication.shared
        let files = try fixture()
        defer { try? FileManager.default.removeItem(at: files.folder) }
        try await createMovie(at: files.movie)
        let url = try await files.finish(gif: ext == "gif", baseName: "preview")
        #expect(await RecordingPreviewController.pixelSize(of: url) == CGSize(width: 128, height: 128))
        weak var released: RecordingPreviewController?
        var closed = 0
        autoreleasepool {
            let preview = RecordingPreviewController(url: url, pixelSize: CGSize(width: 128, height: 128), screen: nil, avoiding: [])
            preview.onClose = { _ in closed += 1 }
            #expect(preview.window?.title == "preview.\(ext)")
            preview.close()
            released = preview
        }
        for _ in 0..<100 where released != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(closed == 1 && released == nil)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    /// 화질 설정은 MP4에만 적용하고, 허용하지 않는 값은 현재 기본값으로 되돌린다.
    @Test @MainActor func formatSettings() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        func values(_ gif: Bool) -> [String] {
            let format = preferences.recordingFormat(gif: gif)
            return ["\(format.fps)", "\(Int(format.maxEdge))", format.codec.rawValue]
        }
        #expect(values(false) == ["30", "3840", "h264"])
        #expect(!preferences.recordingSystemAudio && !preferences.recordingMicrophone)
        #expect(!preferences.recordingClicks && !preferences.recordingKeys)
        #expect(preferences.recordingCompletion == .preview)
        defaults.set(60, forKey: Preferences.Key.recordingFrameRate)
        defaults.set(1920, forKey: Preferences.Key.recordingMaxEdge)
        defaults.set("hevc", forKey: Preferences.Key.recordingCodec)
        #expect(values(false) == ["60", "1920", "hevc"])
        #expect(values(true) == ["10", "1280", "h264"])
        #expect(preferences.recordingFormat(gif: false).dimensions(pixels: CGSize(width: 3000, height: 1501)) == (1920, 960))
        defaults.set(24, forKey: Preferences.Key.recordingFrameRate)
        defaults.set(0, forKey: Preferences.Key.recordingMaxEdge)
        defaults.set("av1", forKey: Preferences.Key.recordingCodec)
        #expect(values(false) == ["30", "3840", "h264"])
    }

    private func fixture() throws -> RecordingFiles {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let files = RecordingFiles(folder: root.appendingPathComponent(".build/record-test-\(UUID())"))
        try files.prepare()
        return files
    }

    /// 잘못된 인코딩이나 취소 후에는 최종 이름의 파일을 남기지 않는다.
    @Test(arguments: [true, false])
    func interrupted(cancel: Bool) async throws {
        let files = try fixture()
        defer { try? FileManager.default.removeItem(at: files.folder) }
        try Data([1, 2, 3]).write(to: files.movie)
        let task = Task {
            defer { files.cleanup() }
            if cancel { withUnsafeCurrentTask { $0?.cancel() } }
            return try await files.finish(gif: false, baseName: "test")
        }
        do {
            _ = try await task.value
            Issue.record("미완성 파일이 저장되었습니다")
        } catch {
            #expect((error is CancellationError) == cancel)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.folder.path).isEmpty)
    }

    /// 이미 취소된 작업도 파일 쓰기 완료를 기다리고, 완료되지 않으면 취소 한도에서 끝낸다.
    @Test @MainActor func waitsAfterCancel() async {
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            var checks = 0
            let completed = await ScreenRecorder.waitForOutput {
                checks += 1
                return checks > 3
            }
            let expired = await ScreenRecorder.waitForOutput(cancelLimit: .milliseconds(100)) { false }
            return (completed, expired, checks)
        }
        let result = await task.value
        #expect(result.0 && !result.1 && result.2 == 4)
    }

    /// 실제 H.264 비디오를 만든 뒤 MP4 보존·GIF 이미지 수와 임시 파일 정리를 확인한다.
    @Test(arguments: [true, false])
    func completes(gif: Bool) async throws {
        let files = try fixture()
        defer { try? FileManager.default.removeItem(at: files.folder) }
        try await createMovie(at: files.movie)
        let result = try await files.finish(gif: gif, baseName: "test")
        files.cleanup()
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.folder.path) == [gif ? "test.gif" : "test.mp4"])
        if gif {
            let source = try #require(CGImageSourceCreateWithURL(result as CFURL, nil))
            #expect(CGImageSourceGetCount(source) == 3)
        } else {
            let asset = AVURLAsset(url: result)
            let video = try await asset.loadTracks(withMediaType: .video)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            #expect(video.count == 1 && audio.isEmpty)
        }
    }

    /// 화면 권한 없이 검사할 수 있도록 합성 프레임을 기록한다.
    private func createMovie(at url: URL, frames: Int = 3) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 128
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 128, kCVPixelBufferHeightKey as String: 128
        ])
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let pool = try #require(adaptor.pixelBufferPool)
        for frame in 0..<frames {
            var buffer: CVPixelBuffer?
            try #require(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess)
            let pixel = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixel, [])
            let address = try #require(CVPixelBufferGetBaseAddress(pixel))
            memset(address, Int32(frame * 90 % 256), CVPixelBufferGetDataSize(pixel))
            CVPixelBufferUnlockBaseAddress(pixel, [])
            // 인코더가 앞 프레임을 처리하는 동안 추가하면 예외로 테스트 프로세스가 종료된다.
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            try #require(adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(frame), timescale: 10)))
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: 10))
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }
}
