import AppKit
import AVFoundation
@preconcurrency import ScreenCaptureKit
import MCaptureCore

/// 녹화 필터가 제외할 대상. 창은 번호로만 다뤄 화면 권한 없이 검사할 수 있다
enum RecordingFilterPlan: Equatable {
    /// 자기 앱을 통째로 제외하고 지정한 창만 되살린다
    case excludingApp(excepting: [CGWindowID])
    /// 자기 앱도 녹화하되 지정한 창만 제외한다
    case excludingWindows([CGWindowID])

    /// hidden은 찍히면 안 되는 창, shown은 찍혀야 하는 창.
    /// exceptingWindows는 앞 규칙을 뒤집으므로 앱을 제외할 때 hidden을 넘기면 오히려 찍힌다.
    init(includeAppWindows: Bool, hidden: [CGWindowID], shown: [CGWindowID]) {
        self = includeAppWindows ? .excludingWindows(hidden) : .excludingApp(excepting: shown)
    }
}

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
    /// GIF 최대 길이에 도달해 스스로 끝냈는지
    private(set) var reachedLimit = false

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

    /// 계획에 적힌 창을 하나라도 찾지 못하면 표시물이 영상에 섞이므로 녹화하지 않는다.
    private static func filter(display: SCDisplay, content: SCShareableContent, plan: RecordingFilterPlan) throws -> SCContentFilter {
        func windows(_ ids: [CGWindowID]) throws -> [SCWindow] {
            let found = content.windows.filter { ids.contains($0.windowID) }
            guard found.count == ids.count else { throw CaptureError.overlayFilterUnavailable }
            return found
        }
        switch plan {
        case .excludingWindows(let ids):
            return SCContentFilter(display: display, excludingWindows: try windows(ids))
        case .excludingApp(let ids):
            let apps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            guard !apps.isEmpty else { throw CaptureError.overlayFilterUnavailable }
            return SCContentFilter(display: display, excludingApplications: apps, exceptingWindows: try windows(ids))
        }
    }

    /// 지정 화면의 로컬 포인트 좌표를 캡처하고 출력만 네이티브 픽셀에서 축소한다.
    /// hidden(찍히면 안 되는 창)과 shown(찍혀야 하는 창)은 부르기 전에 이미 화면에 떠 있어야 한다.
    /// microphone은 권한을 확인한 결과다. 소리는 GIF에 적용하지 않는다.
    func record(screen: NSScreen, rect: CGRect?, gif: Bool, preferences: Preferences, appName: String?,
                hidden: [CGWindowID], shown: [CGWindowID], microphone: Bool = false,
                status: (RecordingStatus) -> Void) async throws -> URL {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else {
            throw CaptureError.noDisplay
        }
        let plan = RecordingFilterPlan(includeAppWindows: preferences.includeAppWindows, hidden: hidden, shown: shown)
        let filter = try Self.filter(display: display, content: content, plan: plan)
        let bounds = CGRect(origin: .zero, size: filter.contentRect.size)
        let source = rect ?? bounds
        guard !source.isEmpty, bounds.contains(source) else { throw CaptureError.noDisplay }
        let format = preferences.recordingFormat(gif: gif)
        let scale = CGFloat(filter.pointPixelScale)
        let size = format.dimensions(pixels: CGSize(width: source.width * scale, height: source.height * scale))
        let config = SCStreamConfiguration()
        config.sourceRect = source
        config.width = size.width
        config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: format.fps)
        config.capturesAudio = !gif && preferences.recordingSystemAudio
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = !gif && microphone
        config.showsCursor = true
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        let files = RecordingFiles(folder: preferences.saveFolder)
        let name = FileNaming.baseName(template: preferences.fileNameTemplate, date: Date(), appName: appName)
        try files.prepare()
        defer { files.cleanup() }
        let recordingConfig = SCRecordingOutputConfiguration()
        recordingConfig.outputURL = files.movie
        recordingConfig.videoCodecType = format.codec.type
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
            if gif && elapsed >= RecordingFormat.gifSeconds {
                reachedLimit = true
                break
            }
            if elapsed != last {
                guard ScreenRecordingPermission.isGranted else { break }
                status(.recording(elapsed: elapsed, remaining: gif ? RecordingFormat.gifSeconds - elapsed : nil))
                last = elapsed
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        phase = .finishing
        status(.finishing(cancelled: Task.isCancelled))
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
