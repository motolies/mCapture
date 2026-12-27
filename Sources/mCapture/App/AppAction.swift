import Foundation

/// 앱의 모든 진입점(메뉴·전역 단축키·URL·제스처)이 실행하는 동작. rawValue는 제스처 바인딩 저장 문자열이라 바꾸지 않는다
enum AppAction: String, CaseIterable, Identifiable {
    case captureArea
    case captureFullscreen
    case captureWindow
    case recognizeText
    case pickColor
    /// 파일 찾기 패널 열기·닫기
    case findFile
    /// 앞 앱의 포커스 창을 마우스 커서가 있는 화면 가운데로
    case centerWindow
    case openImage
    case openSaveFolder
    case showSettings
    case toggleSleepPrevention
    case blankCanvas

    case recapture
    case delay3
    case delay5
    case delay10
    case editorOCR
    case privacyMasks
    case captureHistory
    case stitchImages
    case compareImages
    case commandPalette
    case clipboardHistory
    case leftHalf
    case rightHalf
    case topHalf
    case bottomHalf
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
    case maximizeWindow
    case nextDisplay
    case sleep30
    case sleep60
    case sleep120
    case sleepUntil
    case sleepAlways
    case sleepOff
    case scrollCapture
    case recordArea
    case recordScreen
    case gifArea
    case gifScreen
    case stopRecording
    case cancelRecording
    case displayRecovery
    case checkUpdate

    var id: String { rawValue }

    /// 설정·메뉴·동작 선택에 보이는 이름
    var title: String {
        switch self {
        case .captureArea: "영역 캡처"
        case .captureFullscreen: "전체 화면 캡처"
        case .captureWindow: "창 캡처"
        case .recognizeText: "텍스트 인식"
        case .pickColor: "컬러 피커"
        case .findFile: "파일 찾기"
        case .centerWindow: "창 가운데로 이동"
        case .openImage: "이미지 열기"
        case .openSaveFolder: "저장 폴더 열기"
        case .showSettings: "설정 열기"
        case .toggleSleepPrevention: "잠자기 방지 켜기·끄기"
        case .blankCanvas: "빈 캔버스"
        case .recapture: "마지막 영역 다시 캡처"
        case .delay3: "3초 지연 캡처"
        case .delay5: "5초 지연 캡처"
        case .delay10: "10초 지연 캡처"
        case .editorOCR: "편집기 텍스트·QR 복사"
        case .privacyMasks: "개인정보 가리기"
        case .captureHistory: "캡처 히스토리"
        case .stitchImages: "이미지 이어붙이기"
        case .compareImages: "이미지 비교"
        case .commandPalette: "명령 팔레트"
        case .clipboardHistory: "클립보드 히스토리"
        case .leftHalf: "창 왼쪽 절반"
        case .rightHalf: "창 오른쪽 절반"
        case .topHalf: "창 위쪽 절반"
        case .bottomHalf: "창 아래쪽 절반"
        case .topLeft: "창 왼쪽 위"
        case .topRight: "창 오른쪽 위"
        case .bottomLeft: "창 왼쪽 아래"
        case .bottomRight: "창 오른쪽 아래"
        case .maximizeWindow: "창 최대화"
        case .nextDisplay: "다음 모니터로 창 이동"
        case .sleep30: "30분 잠자기 방지"
        case .sleep60: "1시간 잠자기 방지"
        case .sleep120: "2시간 잠자기 방지"
        case .sleepUntil: "지정 시각까지 잠자기 방지"
        case .sleepAlways: "무기한 잠자기 방지"
        case .sleepOff: "잠자기 방지 끄기"
        case .scrollCapture: "스크롤 캡처"
        case .recordArea: "영역 녹화 · MP4"
        case .recordScreen: "전체 화면 녹화 · MP4"
        case .gifArea: "영역 녹화 · GIF"
        case .gifScreen: "전체 화면 녹화 · GIF"
        case .stopRecording: "녹화 중지 및 저장"
        case .cancelRecording: "녹화 취소"
        case .displayRecovery: "외부 디스플레이 복구"
        case .checkUpdate: "업데이트 확인"
        }
    }

    /// 전역 단축키 슬롯. 단축키가 없는 동작은 nil
    var hotkeyAction: HotKeyCenter.Action? {
        HotKeyCenter.Action.allCases.first { $0.appAction == self }
    }
}
