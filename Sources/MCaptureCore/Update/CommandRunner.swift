import Foundation

/// 끝난 외부 명령의 결과
public struct CommandOutput: Sendable, Equatable {
    /// 종료 코드. 신호로 끝났으면 nil
    public let code: Int32?
    public let stdout: String
    public let stderr: String

    public init(code: Int32?, stdout: String = "", stderr: String = "") {
        self.code = code
        self.stdout = stdout
        self.stderr = stderr
    }

    /// 종료 코드가 0인지
    public var succeeded: Bool { code == 0 }

    /// 기록에 남길 실패 설명 (예: 종료 코드 3: test-requirement: code failed to satisfy…)
    var failure: String {
        let code = code.map(String.init) ?? "신호"
        return "종료 코드 \(code): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
}

/// 외부 명령 실행기. 테스트에서 가짜로 바꿀 수 있게 프로토콜로 둔다
public protocol CommandRunner: Sendable {
    /// 명령을 끝까지 실행하며 그동안 호출한 스레드를 막는다. `program`은 언제나 절대 경로다
    /// 실행 자체를 못 했을 때만 던지고, 0이 아닌 종료 코드는 결과로 돌려준다
    func run(_ program: String, _ arguments: [String]) throws -> CommandOutput
}

/// 시스템의 명령을 그대로 실행한다. 표준 입력은 비어 있다
public struct SystemCommandRunner: CommandRunner {
    public init() {}

    public func run(_ program: String, _ arguments: [String]) throws -> CommandOutput {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()

        // 한쪽만 읽으면 다른 쪽 파이프가 차서 명령이 멈출 수 있어 동시에 읽는다
        let errorReader = PipeReader(stderr.fileHandleForReading)
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let errorOutput = errorReader.wait()
        process.waitUntilExit()
        return CommandOutput(
            code: process.terminationReason == .exit ? process.terminationStatus : nil,
            stdout: String(decoding: output, as: UTF8.self),
            stderr: String(decoding: errorOutput, as: UTF8.self)
        )
    }

    /// 파이프 하나를 다른 스레드에서 끝까지 읽는다. `data`는 쓰기가 끝난 뒤(`group`)에만 읽으므로 안전하다
    private final class PipeReader: @unchecked Sendable {
        private let group = DispatchGroup()
        private var data = Data()

        init(_ handle: FileHandle) {
            // 전역 큐가 붐벼도 읽기가 밀리지 않도록 전용 스레드를 쓴다
            group.enter()
            Thread.detachNewThread { [self] in
                data = handle.readDataToEndOfFile()
                group.leave()
            }
        }

        func wait() -> Data {
            group.wait()
            return data
        }
    }
}
