import AppKit
import AVFoundation
@preconcurrency import ScreenCaptureKit
import MCaptureCore

/// 스트림 종료와 녹화 파일의 쓰기 완료는 별개의 사건이므로 출력 델리게이트까지 기다린다.
@MainActor
final class ScreenRecorder: NSObject, SCStreamDelegate, SCRecordingOutputDelegate {
    enum Phase { case preparing, recording, finishing }
    private(set) var phase: Phase = .preparing
    private var streamFailure: Error?
    private var outputFailure: Error?
    private var finalized = false
    var stopRequested = false
    var saved = false

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in self.streamFailure = error }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in self.outputFailure = error }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in self.finalized = true }
    }

    /// 파일 쓰기가 끝날 때까지 기다리고, 한도를 넘기면 false. 취소되면 그때부터 cancelLimit까지만 더 기다린다.
    /// 취소된 작업에서는 `Task.sleep`이 즉시 끝나므로 취소를 물려받지 않는 별도 Task에서 쉰다.
    static func waitForOutput(limit: Duration = .seconds(15), cancelLimit: Duration = .seconds(5),
                              until done: () -> Bool) async -> Bool {
        var deadline = ContinuousClock.now + limit
        var cancelled = false
        while !done() {
            if Task.isCancelled && !cancelled {
                cancelled = true
                deadline = min(deadline, ContinuousClock.now + cancelLimit)
            }
            guard ContinuousClock.now < deadline else { return false }
            await Task { try? await Task.sleep(for: .milliseconds(50)) }.value
        }
        return true
    }

    /// 지정 화면의 로컬 포인트 좌표를 캡처하고 출력만 네이티브 픽셀에서 축소한다.
    func record(screen: NSScreen, rect: CGRect?, gif: Bool, preferences: Preferences, appName: String?,
                status: (String) -> Void) async throws -> URL {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else {
            throw CaptureError.noDisplay
        }
        let excluded = content.applications.filter { !preferences.includeAppWindows && $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
        let bounds = CGRect(origin: .zero, size: filter.contentRect.size)
        let source = rect ?? bounds
        guard !source.isEmpty, bounds.contains(source) else { throw CaptureError.noDisplay }
        let format = RecordingFormat(gif: gif)
        let scale = CGFloat(filter.pointPixelScale)
        let size = format.dimensions(pixels: CGSize(width: source.width * scale, height: source.height * scale))
        let config = SCStreamConfiguration()
        config.sourceRect = source
        config.width = size.width
        config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: format.fps)
        config.capturesAudio = false
        config.captureMicrophone = false
        config.showsCursor = true
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        let files = RecordingFiles(folder: preferences.saveFolder)
        let name = FileNaming.baseName(template: preferences.fileNameTemplate, date: Date(), appName: appName)
        try files.prepare()
        defer { files.cleanup() }
        let recordingConfig = SCRecordingOutputConfiguration()
        recordingConfig.outputURL = files.movie
        recordingConfig.videoCodecType = .h264
        recordingConfig.outputFileType = .mp4
        let output = SCRecordingOutput(configuration: recordingConfig, delegate: self)
        try stream.addRecordingOutput(output)
        try Task.checkCancellation()
        try await stream.startCapture()
        phase = .recording
        let start = ContinuousClock.now
        var last = -1
        while !stopRequested && !Task.isCancelled && streamFailure == nil && outputFailure == nil && !finalized {
            let elapsed = Int((ContinuousClock.now - start).components.seconds)
            if gif && elapsed >= 30 { break }
            if elapsed != last {
                guard ScreenRecordingPermission.isGranted else { break }
                status(String(format: "%02d:%02d", elapsed / 60, elapsed % 60))
                last = elapsed
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        phase = .finishing
        status(Task.isCancelled ? "취소 중" : "저장 중")
        do { try await stream.stopCapture() }
        catch { streamFailure = streamFailure ?? error }
        // 화면 분리·권한 해제로 스트림이 먼저 끝나도 이미 쓰인 영상은 종료 콜백이 성공하면 보존한다.
        // 취소해도 쓰기가 끝난 뒤에 정리해야 임시 파일이 다시 생기지 않는다.
        let completed = await Self.waitForOutput { finalized || outputFailure != nil }
        try Task.checkCancellation()
        guard completed else { throw streamFailure ?? RecordingError.timeout }
        if let outputFailure { throw outputFailure }
        let url = try await files.finish(gif: gif, baseName: name)
        saved = true
        return url
    }
}
