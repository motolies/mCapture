import Foundation
import Testing
@testable import mCapture

struct CaptureStoreTests {
    private func fixture() throws -> URL {
        let folder = URL.currentDirectory().appending(path: ".build").appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// 실제 인식에서 숫자 사이의 공백이 일부만 남아도 원래 번호를 찾을 수 있어야 한다.
    @Test func numberSearch() {
        let entry = CaptureEntry(id: 1, url: URL(fileURLWithPath: "test.png"), saved: Date(), stamp: "",
                                 text: "010-1234-5678\n1234 567890123456")
        #expect(entry.matches("1234567890123456"))
        #expect(entry.matches("1234 5678 9012 3456"))
        #expect(entry.matches("01012345678"))
        #expect(!entry.matches("56781234"))
        #expect(!entry.matches("1234567890123457"))
        #expect(!entry.matches("---"))
    }

    /// 같은 경로에서 진행 중이던 인식은 새 저장본에 반영하지 않는다.
    @Test func overwriteAndClear() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "사진 'One'.png")
        try Data([1]).write(to: url)
        let path = folder.appending(path: "test.sqlite").path
        let store = try CaptureStore(path: path)
        try store.record(url)
        let first = try #require(store.entries().first)
        try store.finish(first, text: "인식 Results")
        let saved = try #require(CaptureStore(path: path).entries().first)
        #expect(saved.matches("인식"))
        #expect(saved.matches("results"))
        #expect(saved.matches("사진 'one'"))
        try store.record(url)
        try store.finish(first, text: "old")
        let entries = try store.entries()
        #expect(entries.count == 1)
        let second = try #require(entries.first)
        #expect(second.text == nil && second.id != first.id)
        try store.finish(second, text: "new")
        try store.clearText()
        #expect(try store.entries().first?.text == nil)
        try store.clear()
        try store.finish(second, text: "late")
        #expect(try store.entries().isEmpty)
        #expect(try Data(contentsOf: url) == Data([1]))
    }

    /// 외부 변경으로 실패하면 미완료로 남고 새 파일 정보로 다시 시도할 수 있다.
    @Test func retryAndRemove() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "image.png")
        try Data([1]).write(to: url)
        let store = try CaptureStore(path: ":memory:")
        try store.record(url)
        let entry = try #require(store.entries().first)
        try Data([2, 3]).write(to: url)
        #expect(throws: CocoaError.self) { try store.finish(entry, text: "late") }
        #expect(try store.entries().first?.text == nil)
        try store.record(url)
        let fresh = try #require(store.entries().first)
        try store.finish(fresh, text: "완료")
        #expect(try store.entries().first?.text == "완료")
        try store.remove(fresh)
        #expect(try store.entries().isEmpty)
        #expect(try Data(contentsOf: url) == Data([2, 3]))
    }

    /// 파일만 없으면 삭제로 보고, 폴더째 보이지 않으면 기록을 남긴다.
    @Test func deletedOnlyWhenFolderExists() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "image.png")
        try Data([1]).write(to: url)
        #expect(!CaptureEntry.isDeleted(url))
        try FileManager.default.removeItem(at: url)
        #expect(CaptureEntry.isDeleted(url))
        try FileManager.default.removeItem(at: folder)
        #expect(!CaptureEntry.isDeleted(url))
    }

    /// 최근 100개만 유지하며 가장 오래된 원본도 삭제하지 않는다.
    @Test func capacity() throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try CaptureStore(path: ":memory:")
        for i in 0 ... 100 {
            let url = folder.appending(path: "\(i).png")
            try Data().write(to: url)
            try store.record(url)
        }
        let entries = try store.entries()
        #expect(entries.count == 100)
        #expect(entries.last?.url.lastPathComponent == "1.png")
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "0.png").path))
    }
}
