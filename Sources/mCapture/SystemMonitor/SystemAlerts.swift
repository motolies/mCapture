import Foundation
import Network
import UserNotifications

/// 이상 상태가 이어지면 한 번만 알리고 정상 표본이 30초 이어져야 다시 무장한다.
struct AlertGate {
    private var notified = false
    private var since: ContinuousClock.Instant?
    private var last: ContinuousClock.Instant?

    mutating func sample(_ abnormal: Bool, at now: ContinuousClock.Instant, duration: Duration = .seconds(30)) -> Bool {
        // 잠자기 등으로 표본이 끊긴 시간은 연속 관측에 넣지 않는다.
        if let last, now - last > .seconds(5) { since = nil }
        last = now
        guard abnormal != notified else {
            since = nil
            return false
        }
        guard let since else {
            self.since = now
            return false
        }
        guard now - since >= (notified ? .seconds(30) : duration) else { return false }
        notified = abnormal
        self.since = nil
        return abnormal
    }
}

@MainActor
final class SystemAlerts: NSObject, UNUserNotificationCenterDelegate {
    /// 편집기가 앞에 떠 있는 동안에도 시스템 배너를 표시한다.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    private var cpu = AlertGate()
    private var memory = AlertGate()
    private var network = AlertGate()
    private var path: NWPathMonitor?
    private var offline: Bool?

    /// 네트워크 상태는 외부 호스트에 요청을 보내지 않고 시스템 경로로 확인한다.
    func setEnabled(_ enabled: Bool) {
        guard enabled != (path != nil) else { return }
        if enabled {
            UNUserNotificationCenter.current().delegate = self
            let monitor = NWPathMonitor()
            path = monitor
            monitor.pathUpdateHandler = { [weak self, weak monitor] update in
                let disconnected = update.status != .satisfied
                Task { @MainActor in
                    guard let self, let monitor, self.path === monitor else { return }
                    self.offline = disconnected
                }
            }
            monitor.start(queue: .main)
        } else {
            path?.cancel()
            path = nil
            offline = nil
            cpu = AlertGate()
            memory = AlertGate()
            network = AlertGate()
        }
    }

    func sample(_ snapshot: SystemSnapshot, preferences: Preferences) {
        guard path != nil else { return }
        let now = snapshot.time
        if let load = snapshot.cpu?.total,
           cpu.sample(load > Double(preferences.monitorCPUThreshold.percent), at: now) {
            notify("CPU 사용률이 30초 넘게 높습니다")
        }
        if memory.sample(snapshot.memory.pressurePercent > Double(preferences.monitorMemoryThreshold.percent), at: now) {
            notify("메모리 압력이 30초 넘게 높습니다")
        }
        if let offline, network.sample(offline, at: now, duration: .seconds(10)) {
            notify("네트워크 연결이 10초 이상 끊겼습니다")
        }
    }

    private func notify(_ message: String) {
        let content = UNMutableNotificationContent()
        content.title = message
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { error in
            if let error { Log.monitor.error("알림 전송 실패: \(error.localizedDescription)") }
        }
    }
}
