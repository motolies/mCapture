import AVFoundation
import MCaptureCore

/// 녹화 영상의 앞뒤 자르기. 원본은 건드리지 않고 같은 폴더에 새 파일을 만든다
enum RecordingTrim {
    /// 재생기에서 고른 시작·끝을 영상 길이 안의 구간으로 바꾼다. 고르지 않은 쪽은 영상의 처음·끝이다
    /// 구간이 비었거나 영상 전체이면 자를 것이 없으므로 nil
    static func range(start: CMTime, end: CMTime, duration: CMTime) -> CMTimeRange? {
        guard duration.isNumeric, duration > .zero else { return nil }
        let from = start.isNumeric ? max(.zero, start) : .zero
        let to = end.isNumeric ? min(duration, end) : duration
        guard from < to, (from > .zero || to < duration) else { return nil }
        return CMTimeRange(start: from, end: to)
    }

    /// 다시 인코딩하지 않고 구간만 내보낸다. 완성된 뒤에만 "<원본>-trim" 이름으로 노출한다.
    static func export(_ source: URL, range: CMTimeRange) async throws -> URL {
        let folder = source.deletingLastPathComponent()
        let files = RecordingFiles(folder: folder)
        try files.prepare()
        defer { files.cleanup() }
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough) else {
            throw RecordingError.invalidVideo
        }
        session.timeRange = range
        try await session.export(to: files.movie, as: .mp4)
        let target = FileNaming.uniqueURL(in: folder, baseName: source.deletingPathExtension().lastPathComponent + "-trim", ext: "mp4") {
            FileManager.default.fileExists(atPath: $0.path)
        }
        try FileManager.default.moveItem(at: files.movie, to: target)
        return target
    }
}
