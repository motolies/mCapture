import AVFoundation
import ImageIO
import Testing
@testable import mCapture

struct RecordingTests {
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

    /// 화면 권한 없이 검사할 수 있도록 세 장의 합성 프레임을 기록한다.
    private func createMovie(at url: URL) async throws {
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
        for frame in 0..<3 {
            var buffer: CVPixelBuffer?
            try #require(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess)
            let pixel = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixel, [])
            let address = try #require(CVPixelBufferGetBaseAddress(pixel))
            memset(address, Int32(frame * 90), CVPixelBufferGetDataSize(pixel))
            CVPixelBufferUnlockBaseAddress(pixel, [])
            // 인코더가 앞 프레임을 처리하는 동안 추가하면 예외로 테스트 프로세스가 종료된다.
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            try #require(adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(frame), timescale: 10)))
        }
        writer.endSession(atSourceTime: CMTime(value: 3, timescale: 10))
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }
}
