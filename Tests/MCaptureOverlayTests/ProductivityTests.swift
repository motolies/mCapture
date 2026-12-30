import Foundation
import Testing
import MCaptureCore
@testable import mCapture

struct ProductivityTests {
    @Test func commandSearch() {
        #expect(AppAction.captureArea.matches("ㅇㅇㅋㅊ"))
        #expect(AppAction.captureArea.matches("영역 캡처"))
        #expect(AppAction.captureArea.matches("capture AREA"))
        #expect(AppAction.recognizeText.matches("OCR"))
        #expect(!AppAction.recordArea.matches("GIF"))
        #expect(AppAction.recordArea.matches("screen recording"))
        #expect(AppAction.recordScreen.matches("full screen MP4"))
        #expect(AppAction.gifArea.matches("record gif"))
        #expect(AppAction.scrollCapture.matches("scrolling screenshot"))
        #expect(AppAction.recapture.matches("repeat capture"))
        #expect(!AppAction.gifScreen.matches("mp4"))
        for layout in WindowLayout.allCases {
            #expect(AppAction(rawValue: layout.rawValue) != nil)
        }
    }

    @Test @MainActor func compatibleSettings() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        #expect(!prefs.clipboardEnabled && !prefs.systemAlerts)
        #expect(prefs.historyEnabled && prefs.historyIndexing)
        #expect(prefs.recordingCountdown == 3)
        #expect(prefs.annotationRedactMode == .solid)
        prefs.annotationRedactMode = .pixelate
        #expect(Preferences(defaults: defaults).annotationRedactMode == .pixelate)
        #expect(HotKeyCenter.Action.allCases.suffix(5).map { prefs.hotkey(for: $0).key } == ["2", "k", "v", "r", "s"])
        #expect(Set(HotKeyCenter.Action.allCases.map { prefs.hotkey(for: $0).stringValue }).count == HotKeyCenter.Action.allCases.count)
        #expect(prefs.recordingRegionStyle == .dimBorder)
        defaults.set("unknown", forKey: Preferences.Key.recordingRegionStyle)
        #expect(prefs.recordingRegionStyle == .dimBorder)
        let conflict = prefs.hotkey(for: .recapture)
        prefs.setHotkey(conflict, for: .window)
        #expect(HotKeyCenter.Action.allCases.first { prefs.hotkey(for: $0) == conflict } == .window)
    }

    @Test @MainActor func permissionFailure() {
        #expect(WindowCenterer.map(.api(.apiDisabled, "AXPosition"), app: "test") == .permissionDenied)
    }

    @Test func layouts() {
        let left = CGRect(x: -901, y: 100, width: 901, height: 701)
        let right = CGRect(x: 0, y: 0, width: 1920, height: 1056)
        let current = CGRect(x: -550, y: 125, width: 530, height: 390)
        #expect(WindowLayout.nextDisplay.destination(for: current, screens: [left, right], pointer: right) == right)
        #expect(WindowLayout.nextDisplay.destination(for: current, screens: [left], pointer: left) == nil)
        let top = WindowLayout.topLeft.frame(current, in: left)
        let bottom = WindowLayout.bottomRight.frame(current, in: left)
        #expect(top.maxX == bottom.minX && top.minY == bottom.maxY)
        #expect(top.union(bottom) == left)
        let restricted = WindowLayout.topRight.frame(current, in: left, keepSize: true)
        #expect(restricted.maxX == left.maxX && restricted.maxY == left.maxY)
        #expect(restricted.size == current.size)
        #expect(WindowLayout.maximizeWindow.frame(current, in: right) == right)
    }

    /// 키우려던 방향이 목표에 못 미칠 때만 다시 키운다.
    @Test @MainActor func growthRetry() {
        let original = CGSize(width: 800, height: 600), desired = CGSize(width: 1920, height: 1050)
        #expect(WindowCenterer.needsGrowth(from: original, to: desired, actual: CGSize(width: 1440, height: 1050)))
        #expect(WindowCenterer.needsGrowth(from: original, to: desired, actual: CGSize(width: 1920, height: 875)))
        #expect(!WindowCenterer.needsGrowth(from: original, to: desired, actual: desired))
        #expect(!WindowCenterer.needsGrowth(from: desired, to: original, actual: CGSize(width: 700, height: 500)))
    }

    @Test(arguments: [10, 30]) func sustainedAlerts(seconds: Int) {
        var gate = AlertGate()
        var events = [Int]()
        let start = ContinuousClock.now
        for i in 0...180 {
            let high = i != 5 && !(50...78).contains(i) && !(90...120).contains(i)
            if gate.sample(high, at: start + .seconds(i), duration: .seconds(seconds)) { events.append(i) }
        }
        #expect(events == [6 + seconds, 121 + seconds])
        var gap = AlertGate()
        let first = gap.sample(true, at: start)
        let afterGap = gap.sample(true, at: start + .seconds(31))
        #expect(!first && !afterGap)
    }

    @Test @MainActor func timerExpiration() async throws {
        let now = Date()
        #expect(SleepPreventer.remaining(until: now.addingTimeInterval(7200), now: now) == "02:00:00")
        let timer = SleepPreventer()
        defer { timer.setActive(false) }
        #expect(!timer.start(until: now.addingTimeInterval(-1)))
        try #require(timer.start(until: Date().addingTimeInterval(0.2)))
        try await Task.sleep(for: .milliseconds(1400))
        #expect(!timer.isActive && timer.deadline == nil)
    }
}
