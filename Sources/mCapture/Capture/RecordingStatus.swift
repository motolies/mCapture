/// 녹화의 진행 단계. 메뉴바와 컨트롤 바가 같은 값에서 문자열을 만든다
enum RecordingStatus: Equatable {
    case preparing
    case countdown(Int)
    /// 초 단위 경과 시간. 길이 제한이 있으면(GIF) 남은 시간도 담는다
    case recording(elapsed: Int, remaining: Int?)
    case finishing(cancelled: Bool)

    var label: String {
        switch self {
        case .preparing: "준비 중"
        case .countdown(let seconds): "\(seconds)초 후"
        case .recording(_, let remaining?): Self.clock(remaining) + " 남음"
        case .recording(let elapsed, nil): Self.clock(elapsed)
        case .finishing(let cancelled): cancelled ? "취소 중" : "저장 중"
        }
    }

    private static func clock(_ seconds: Int) -> String {
        let rest = seconds % 60
        return "\(seconds / 60 < 10 ? "0" : "")\(seconds / 60):\(rest < 10 ? "0" : "")\(rest)"
    }
}
