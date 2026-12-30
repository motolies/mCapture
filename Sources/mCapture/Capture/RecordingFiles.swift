import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import MCaptureCore

enum RecordingError: LocalizedError {
    case invalidVideo, invalidGIF, insufficientSpace, timeout

    var errorDescription: String? {
        switch self {
        case .invalidVideo: "완성된 비디오를 확인하지 못했습니다."
        case .invalidGIF: "GIF 변환에 실패했습니다."
        case .insufficientSpace: "녹화 파일을 저장할 공간이 부족합니다."
        case .timeout: "녹화 종료 확인 시간이 초과되었습니다."
        }
    }
}

/// MP4 녹화의 비디오 코덱
enum RecordingCodec: String, CaseIterable, Identifiable {
    case h264
    case hevc

    var id: String { rawValue }

    var title: String {
        switch self {
        case .h264: "H.264 (호환성)"
        case .hevc: "HEVC (작은 용량)"
        }
    }

    var type: AVVideoCodecType { self == .hevc ? .hevc : .h264 }
}

struct RecordingFormat {
    /// GIF 최대 길이(초)
    static let gifSeconds = 30
    static let frameRates = [15, 30, 60]
    static let maxEdges = [3840, 1920, 1280]
    let gif: Bool
    let fps: Int32
    /// 긴 변의 상한(픽셀)
    let maxEdge: CGFloat
    let codec: RecordingCodec

    /// GIF는 화질 설정과 무관하게 10fps·1280으로 고정한다. 중간 영상도 항상 H.264로 만든다.
    init(gif: Bool, fps: Int = 30, maxEdge: Int = 3840, codec: RecordingCodec = .h264) {
        self.gif = gif
        self.fps = gif ? 10 : Int32(fps)
        self.maxEdge = gif ? 1280 : CGFloat(maxEdge)
        self.codec = gif ? .h264 : codec
    }

    /// 인코더에 맞게 짝수 크기로 맞추고 원본을 확대하지 않는다.
    func dimensions(pixels: CGSize) -> (width: Int, height: Int) {
        let scale = min(1, maxEdge / max(pixels.width, pixels.height))
        func even(_ value: CGFloat) -> Int { max(2, Int((value * scale / 2).rounded()) * 2) }
        return (even(pixels.width), even(pixels.height))
    }

    /// 원본의 가변 프레임 간격과 무관하게 0.1초마다 정지 영상을 선택한다.
    static func gifTimes(seconds: Double) -> [CMTime] {
        guard seconds.isFinite, seconds > 0 else { return [] }
        return (0..<Int(ceil(min(seconds, Double(gifSeconds)) * 10))).map { CMTime(value: Int64($0), timescale: 10) }
    }
}

/// 원본 폴더 안에서만 임시 파일을 사용한다. 최종 확정은 한 번의 파일 이동이다.
struct RecordingFiles: Sendable {
    let folder: URL
    private let token = ".mcapture-" + UUID().uuidString
    var movie: URL { folder.appendingPathComponent(token + ".mp4") }
    var animation: URL { folder.appendingPathComponent(token + ".gif") }

    func prepare() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.checkSpace(available: folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity)
    }

    static func checkSpace(available: Int?) throws {
        if let available, available < 1_048_576 { throw RecordingError.insufficientSpace }
    }

    /// 성공·실패·취소 모두 자신이 만든 미확정 파일만 정리한다.
    func cleanup() {
        for url in [movie, animation] where FileManager.default.fileExists(atPath: url.path) {
            do { try FileManager.default.removeItem(at: url) }
            catch { Log.capture.error("녹화 임시 파일 정리 실패: \(error.localizedDescription)") }
        }
    }

    /// 녹화 종료 콜백 이후에만 호출한다. 읽을 수 있는 비디오가 없으면 결과를 노출하지 않는다.
    func finish(gif: Bool, baseName: String) async throws -> URL {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: movie)
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0, try await !asset.loadTracks(withMediaType: .video).isEmpty else {
            throw RecordingError.invalidVideo
        }
        if gif { try await encodeGIF(asset: asset, seconds: seconds) }
        try Task.checkCancellation()
        let target = FileNaming.uniqueURL(in: folder, baseName: baseName, ext: gif ? "gif" : "mp4") {
            FileManager.default.fileExists(atPath: $0.path)
        }
        try FileManager.default.moveItem(at: gif ? animation : movie, to: target)
        return target
    }

    /// 한 장씩 디코딩해 전 프레임의 원본 비트맵을 메모리에 쌓지 않는다.
    private func encodeGIF(asset: AVURLAsset, seconds: Double) async throws {
        let times = RecordingFormat.gifTimes(seconds: seconds)
        guard let destination = CGImageDestinationCreateWithURL(animation as CFURL, UTType.gif.identifier as CFString,
                                                                 times.count, nil) else { throw RecordingError.invalidGIF }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary:
            [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceAfter = .zero
        generator.requestedTimeToleranceBefore = .zero
        for time in times {
            try Task.checkCancellation()
            let (image, _) = try await generator.image(at: time)
            autoreleasepool {
                CGImageDestinationAddImage(destination, image, [kCGImagePropertyGIFDictionary:
                    [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary)
            }
        }
        guard CGImageDestinationFinalize(destination),
              let source = CGImageSourceCreateWithURL(animation as CFURL, nil),
              CGImageSourceGetCount(source) == times.count,
              CGImageSourceGetStatus(source) == .statusComplete else { throw RecordingError.invalidGIF }
    }
}
