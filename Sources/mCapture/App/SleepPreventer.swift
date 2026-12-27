import Foundation
import IOKit.pwr_mgt
import MCaptureCore

/// 시스템 유휴 잠자기 방지. caffeinate -i와 같은 전원 관리 assertion이고 화면은 평소대로 꺼진다
/// 앱이 끝나면(비정상 종료 포함) 시스템이 assertion을 풀어 주므로 따로 정리하지 않는다
/// 상태는 저장하지 않아 실행할 때마다 꺼진 채로 시작한다
@MainActor
final class SleepPreventer {
    private var assertionID: IOPMAssertionID?

    private(set) var deadline: Date?
    private var timer: Task<Void, Never>?
    var onChange: (() -> Void)?

    /// 절대 시각을 다시 확인하므로 잠자기에서 깨어나거나 시스템 시각이 바뀌어도 만료된다.
    func start(until date: Date?) -> Bool {
        guard date.map({ $0 > Date() }) ?? true, setActive(true) else { return false }
        deadline = date
        if date != nil {
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, let end = self.deadline else { return }
                    if Date() >= end { self.setActive(false) }
                    self.onChange?()
                }
            }
        }
        return true
    }

    /// 남은 시간을 올림해 만료 직전까지 1초 이상 표시한다.
    static func remaining(until end: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(ceil(end.timeIntervalSince(now))))
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    var isActive: Bool { assertionID != nil }

    /// 켜거나 끈다. 이미 그 상태면 아무것도 하지 않는다. 켜기에 실패하면 false
    /// assertion 이름에 앱 이름을 넣어 `pmset -g assertions`에서 사용 중인 앱과 개발 빌드가 구분된다
    /// pmset은 ASCII가 아닌 이름을 빈 문자열로 보여 주므로 이름은 영문으로 둔다
    @discardableResult
    func setActive(_ active: Bool) -> Bool {
        timer?.cancel()
        timer = nil
        deadline = nil
        if active {
            guard assertionID == nil else { return true }
            var id = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "\(AppVariant.current.displayName) prevent idle sleep" as CFString,
                &id
            )
            guard result == kIOReturnSuccess else {
                Log.app.error("잠자기 방지 켜기 실패: \(result)")
                return false
            }
            assertionID = id
            Log.app.info("잠자기 방지 켜짐")
        } else if let id = assertionID {
            IOPMAssertionRelease(id)
            assertionID = nil
            Log.app.info("잠자기 방지 꺼짐")
        }
        return true
    }
}
