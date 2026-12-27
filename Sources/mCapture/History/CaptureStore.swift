import Foundation
import SQLite3

/// 같은 경로에 덮어써도 이전 OCR 작업과 구별되도록 저장마다 새 번호를 발급한다.
struct CaptureEntry: Identifiable, Equatable, Sendable {
    let id: Int64
    let url: URL
    let saved: Date
    let stamp: String
    let text: String?

    /// 파일명과 이미지 속 글자를 대소문자 구분 없이 검색한다.
    func matches(_ query: String) -> Bool {
        if query.isEmpty || url.lastPathComponent.localizedCaseInsensitiveContains(query) { return true }
        guard let text else { return false }
        if text.localizedCaseInsensitiveContains(query) { return true }

        // OCR이 번호의 일부 구분자만 읽을 수 있다. 줄을 넘거나 다른 문자를 건너뛰어 숫자를 합치지 않는다.
        let digits = query.filter { !$0.isWhitespace && $0 != "-" }
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber) else { return false }
        return text.split(whereSeparator: \.isNewline).contains { line in
            line.filter { !$0.isWhitespace && $0 != "-" }.contains(digits)
        }
    }

    /// 외부에서 바꾼 파일은 같은 크기로 덮어써도 수정 시각과 파일 번호로 구별한다.
    static func stamp(_ url: URL) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let date = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return "\(date):\(size):\(inode)"
    }

    /// 없는 파일이 실제로 지워진 것인지. 상위 폴더도 없으면 외장 디스크 분리 등 일시적인 접근 불가로 본다.
    static func isDeleted(_ url: URL) -> Bool {
        !FileManager.default.fileExists(atPath: url.path)
            && FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path)
    }
}

/// 파일 저장과 독립적인 로컬 색인. 한 소유자가 순서대로 갱신하며 OCR은 DB 밖에서 수행한다.
final class CaptureStore {
    private let db: OpaquePointer

    init(path: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(path, &handle) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw CocoaError(.fileWriteUnknown)
        }
        db = handle
        try run("PRAGMA secure_delete = ON")
        try run("""
            CREATE TABLE IF NOT EXISTS captures (
                id INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL UNIQUE,
                saved REAL NOT NULL, stamp TEXT NOT NULL, content TEXT
            )
            """)
        try run("""
            CREATE TRIGGER IF NOT EXISTS limit_captures AFTER INSERT ON captures
            BEGIN
                DELETE FROM captures WHERE id IN (SELECT id FROM captures ORDER BY saved DESC, id DESC LIMIT -1 OFFSET 100);
            END
            """)
    }

    deinit { sqlite3_close(db) }

    /// 경로 교체·기존 텍스트 무효화·오래된 행 삭제는 한 문장으로 확정한다.
    func record(_ url: URL, saved: Date = Date()) throws {
        try run("INSERT OR REPLACE INTO captures(path, saved, stamp) VALUES(?, ?, ?)",
                [url.path, String(saved.timeIntervalSince1970), try CaptureEntry.stamp(url)])
    }

    /// 교체 또는 삭제가 먼저 끝났으면 늦은 인식 결과를 버린다.
    func finish(_ entry: CaptureEntry, text: String) throws {
        guard try CaptureEntry.stamp(entry.url) == entry.stamp else { throw CocoaError(.fileReadCorruptFile) }
        try run("UPDATE captures SET content = ? WHERE id = ? AND stamp = ?", [text, String(entry.id), entry.stamp])
    }

    func remove(_ entry: CaptureEntry) throws {
        try run("DELETE FROM captures WHERE id = ?", [String(entry.id)])
    }

    func clear() throws { try run("DELETE FROM captures") }

    func clearText() throws { try run("UPDATE captures SET content = NULL WHERE content IS NOT NULL") }

    /// 최근 저장순으로 읽되 원본 이미지 데이터는 보관하지 않는다.
    func entries() throws -> [CaptureEntry] {
        var entries = [CaptureEntry]()
        try run("SELECT id, path, saved, stamp, content FROM captures ORDER BY saved DESC, id DESC") { row in
            entries.append(CaptureEntry(
                id: sqlite3_column_int64(row, 0),
                url: URL(fileURLWithPath: String(cString: sqlite3_column_text(row, 1))),
                saved: Date(timeIntervalSince1970: sqlite3_column_double(row, 2)),
                stamp: String(cString: sqlite3_column_text(row, 3)),
                text: sqlite3_column_text(row, 4).map { String(cString: $0) }
            ))
        }
        return entries
    }

    /// 쿼리에 사용자 문자열을 삽입하지 않고 바인딩한다.
    private func run(_ sql: String, _ args: [String] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CocoaError(.fileReadCorruptFile)
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in args.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1,
                                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: row(statement)
            case SQLITE_DONE: return
            default: throw CocoaError(.fileWriteUnknown)
            }
        }
    }
}
