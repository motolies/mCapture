import AppKit
import Testing
@testable import mCapture

struct CaptureFlowTests {
    /// 화면 순서와 무관하게 원래 화면의 실제 픽셀 사각형만 유효하다.
    @Test func originalPixels() {
        let rect = CGRect(x: 25, y: 61, width: 77, height: 11)
        let region = CaptureRegion(id: 1, width: 200, height: 100, scale: 2, rect: rect)
        #expect(region.matches(id: 1, width: 200, height: 100, scale: 2))
        #expect(region.rect == rect)
        #expect(!region.matches(id: 2, width: 200, height: 100, scale: 2))
        #expect(!region.matches(id: 1, width: 200, height: 100, scale: 1))
        #expect(!region.matches(id: 1, width: 100, height: 50, scale: 2))
        #expect(!CaptureRegion(id: 1, width: 100, height: 100, scale: 1, rect: rect)
            .matches(id: 1, width: 100, height: 100, scale: 1))
    }

    /// 권한이 없으면 잠금을 풀고, 준비 중인 작업은 화면 변경으로 취소할 수 있다.
    @Test @MainActor func exclusiveCapture() async throws {
        let preferences = Preferences.shared
        var requests = 0
        let coordinator = CaptureCoordinator(preferences: preferences, exporter: Exporter(preferences: preferences)) {
            requests += 1
            return requests > 1
        }
        coordinator.captureArea()
        #expect(!coordinator.isCapturing)
        coordinator.delayed(seconds: 10)
        coordinator.scrollCapture()
        coordinator.record(gif: true, fullscreen: true)
        #expect(requests == 2)
        #expect(coordinator.isCapturing && coordinator.blocksGestures)
        coordinator.screenChanged()
        for _ in 0..<100 where coordinator.isCapturing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!coordinator.isCapturing && !coordinator.hasRecording)
    }

    /// 선택·카운트다운 단계만 제스처를 막고 녹화·스크롤 캡처 중에는 허용한다.
    @Test @MainActor func gestureBlocking() {
        #expect(!CaptureCoordinator.blocksGestures(isCapturing: false, isRecording: false, isScrolling: false))
        #expect(CaptureCoordinator.blocksGestures(isCapturing: true, isRecording: false, isScrolling: false))
        #expect(!CaptureCoordinator.blocksGestures(isCapturing: true, isRecording: true, isScrolling: false))
        #expect(!CaptureCoordinator.blocksGestures(isCapturing: true, isRecording: false, isScrolling: true))
    }

    /// 대상 화면의 구성이 그대로면 다른 화면이 늘거나 줄어도 유지로 판정한다.
    @Test func activeDisplay() {
        let frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let target = CaptureDisplay(id: 1, frame: frame, scale: 2)
        let other = CaptureDisplay(id: 2, frame: frame.offsetBy(dx: 1440, dy: 0), scale: 1)
        #expect(target.remains(in: [target]))
        #expect(target.remains(in: [other, target]))
        #expect(!target.remains(in: [other]))
        #expect(!target.remains(in: [CaptureDisplay(id: 1, frame: frame, scale: 1)]))
        #expect(!target.remains(in: [CaptureDisplay(id: 1, frame: frame.offsetBy(dx: 1, dy: 0), scale: 2)]))
    }

    /// 취소 시 다음 초로 넘어가거나 출력을 허용하지 않는다.
    @Test @MainActor func cancelDelay() async {
        var ticks: [Int] = []
        let task = Task {
            try await CaptureCountdown.wait(seconds: 3) { seconds in
                ticks.append(seconds)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ticks == [3])
    }
}
