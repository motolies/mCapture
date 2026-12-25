import Foundation

/// 앱이 끝난 뒤 같은 번들을 다시 여는 도우미 프로세스
///
/// 실행 파일을 직접 실행하지 않고 `open`으로 연다. LaunchServices가 띄워야 앱의 책임 프로세스가 자기 자신이 되어
/// 화면 기록 같은 권한이 유지된다. 직접 실행하면 권한 판정이 띄운 쪽을 따라간다
enum AppRelauncher {
    /// 앱이 끝나기를 0.2초마다 확인하며 30초까지 기다렸다가 번들을 연다. 넘으면 열지 않고 끝낸다
    /// 값은 모두 위치 인자로 받는다 ($1 = pid, $2 = 번들 경로, 나머지 = 앱에 넘길 인자)
    static let script = """
        pid=$1
        app=$2
        shift 2
        tries=0
        while /bin/kill -0 "$pid" 2>/dev/null; do
            [ "$tries" -lt 150 ] || exit 1
            tries=$((tries + 1))
            /bin/sleep 0.2
        done
        if [ "$#" -gt 0 ]; then
            exec /usr/bin/open -n "$app" --args "$@"
        fi
        exec /usr/bin/open -n "$app"
        """

    /// `/bin/sh`에 넘길 인자. 값을 스크립트 문자열에 끼워 넣지 않아 경로에 공백이나 따옴표가 있어도 안전하다
    static func shellArguments(pid: Int32, bundle: URL, arguments: [String]) -> [String] {
        ["-c", script, "sh", String(pid), bundle.path] + arguments
    }

    /// 도우미를 띄운다. 종료가 확정된 뒤에만 부른다 (앱이 계속 돌면 30초 뒤 아무것도 열지 않고 끝난다)
    /// 처음 실행할 때 받은 인자는 그대로 넘기고 환경 변수는 넘기지 않는다. 리허설 주소도 넘어가지 않으므로
    /// 리허설 앱은 다시 시작하면 업데이터가 꺼진다
    static func relaunchAfterExit(
        bundle: URL = Bundle.main.bundleURL,
        arguments: [String] = Array(ProcessInfo.processInfo.arguments.dropFirst())
    ) {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = shellArguments(
            pid: ProcessInfo.processInfo.processIdentifier, bundle: bundle, arguments: arguments
        )
        // open은 자기 환경 변수를 여는 앱에 물려주므로 도우미부터 비운다
        process.environment = [:]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            Log.update.notice("종료 뒤 다시 열기 도우미를 띄움")
        } catch {
            Log.update.error("다시 열기 도우미를 띄우지 못함: \(error.localizedDescription, privacy: .public)")
        }
    }
}
