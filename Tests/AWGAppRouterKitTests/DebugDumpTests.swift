import XCTest
@testable import AWGAppRouterKit

/// route-debug гейт писал дампы через NSLog — на Tahoe интерполяция Swift
/// вырезается как <private>, а режим private_data из log config удалён вовсе
/// (живая сессия 02.12: гейт есть, дампов не видно). Ремонт: файл 0600 +
/// бюджет на источник. Тестируем чисто писатель — гейт-проверка остаётся
/// у демона (демон юнит-тестов не имеет по дизайну).
final class DebugDumpTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dbg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func testPath() -> String { dir.appendingPathComponent("dump.log").path }

    private func read(_ path: String) -> String {
        (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }

    func testHex() {
        XCTAssertEqual(DebugDump.hex(Data([0x00, 0xff, 0x0a, 0x10])), "00ff0a10")
        XCTAssertEqual(DebugDump.hex(Data()), "")
    }

    /// время в дампе — epoch с миллисекундами: сопоставляем с независимым
    /// наблюдателем (pf-watch) по одной шкале, локальные таймзоны не мешают
    func testStamp() {
        XCTAssertEqual(DebugDump.stamp(Date(timeIntervalSince1970: 1_764_630_000.25)),
                       "1764630000.250")
        XCTAssertTrue(DebugDump.stamp().range(of: #"^\d{10}\.\d{3}$"#,
                                              options: .regularExpression) != nil)
    }

    func testBudgetAndLines() throws {
        let p = testPath()
        let d = DebugDump(path: p, budget: 2)
        XCTAssertTrue(d.write("first"))
        XCTAssertTrue(d.write("second"))
        XCTAssertFalse(d.write("third"))          // бюджет исчерпан — молчим
        XCTAssertEqual(read(p), "first\nsecond\n") // ровно 2 строки, дописки нет
    }

    func testFileCreatedRootOnly() throws {
        let p = testPath()
        DebugDump(path: p, budget: 1).write("x")
        let mode = try FileManager.default.attributesOfItem(atPath: p)[.posixPermissions] as? mode_t
        XCTAssertEqual(mode, 0o600)               // дампы wire-байтов — только root
    }

    func testOpenFailureIsSilent() throws {
        let d = DebugDump(path: "/no/such/dir-\(UUID().uuidString)/x.log", budget: 5)
        XCTAssertFalse(d.write("x"))              // нет краша, нет ветвления на_error
        XCTAssertFalse(d.write("x"))              // повтор тоже false (не reset)
    }

    /// два независимых писателя (PF_ROUTE-поток и WS-поток демона) ливят в
    /// один файл: строки не должны перемешиваться/затирать друг друга
    func testConcurrentWritersDoNotInterleave() throws {
        let p = testPath()
        let a = DebugDump(path: p, budget: 100)
        let b = DebugDump(path: p, budget: 100)
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            let d = i == 0 ? a : b
            for n in 0..<100 { d.write("w\(i)-\(n)") }
        }
        let lines = read(p).split(separator: "\n")   // терминальный \n пустой строки не даёт
        XCTAssertEqual(lines.count, 200)
        let all = Set(lines.map(String.init))
        XCTAssertEqual(all.count, 200)            // ни одной склеенной строки
        XCTAssertTrue(all.isSubset(of: Set((0..<100).flatMap { n in ["w0-\(n)", "w1-\(n)"] })))
    }
}
