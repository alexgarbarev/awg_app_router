import XCTest
@testable import AWGAppRouterKit

/// LR-40 слой 2 (G-3/G-4 ревью 02.12: «нет ротации»): трасса утихла, но
/// механизм вечного append остался — launchd льёт stderr демона в daemonLog,
/// box пишет `>> boxLog`. Рост в здоровом прогоне копеечный (уровень
/// warning/✗), а вот crash-loop (launchd KeepAlive перезапускает демона
/// бесконечно) раздувает лог мгновенно — и именно на перезапусках наш
/// страж и сработает (вызов на старте демона и перед стартом box). Плюс
/// часовой guard на тике. Контракт copytruncate-подобного трима: файл
/// дороже колпака → сохраняем ХВОСТ (первые keepBytes байт от конца,
/// выровненный до перевода строки), голова выбрасывается.
final class LogRotateTests: XCTestCase {
    private var dir: String!
    private var file: String!

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "logrotate-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        file = dir + "/test.log"
    }
    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func make(_ lines: Int) {
        // «AHEAD\n» (голова) + lines строк по 10 байт + свежий хвост «XVOST\n»
        var data = Data("AHEAD\n".utf8)
        for _ in 0..<lines { data.append(Data("l12345678\n".utf8)) }
        data.append(Data("XVOST\n".utf8))
        try! data.write(to: URL(fileURLWithPath: file))
    }

    func testUnderCapUntouched() throws {
        make(100)
        let modBefore = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: file)[.modificationDate] as? Date)
        let trimmed = try LogRotate.trimIfOversized(file, maxBytes: 4096, keepBytes: 512)
        XCTAssertFalse(trimmed)
        let raw = try Data(contentsOf: URL(fileURLWithPath: file))
        XCTAssertEqual(raw.count, 6 + 1000 + 6, "короче колпака — не трогаем вообще")
        XCTAssertEqual(try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: file)[.modificationDate] as? Date),
            modBefore, "не должно даже трогать mtime (зачем будить диск)")
    }

    func testOversizedKeepsAlignedTail() throws {
        make(1000)
        let trimmed = try LogRotate.trimIfOversized(file, maxBytes: 4096, keepBytes: 512)
        XCTAssertTrue(trimmed)
        let raw = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertLessThanOrEqual(raw.utf8.count, 512)
        XCTAssertGreaterThanOrEqual(raw.utf8.count, 512 - 10,
                                    "хвост ≈ keepBytes, минус огрызок первой строки")
        XCTAssertTrue(raw.hasSuffix("XVOST\n"), "свежие строки обязаны выжить")
        XCTAssertFalse(raw.contains("AHEAD"), "голова выброшена")
        XCTAssertTrue(raw.hasPrefix("l"), "начало — с целой строки, не с огрызка")
    }

    func testNoNewlineKeepsRawTail() throws {
        // строка-монстр без \n (паника без перевода строки): хвост сохраняем
        // как есть — лучше огрызок, чем ничего
        var monster = Data(repeating: UInt8(ascii: "b"), count: 10_000)
        monster.append(Data("TAIL".utf8))
        try monster.write(to: URL(fileURLWithPath: file))
        XCTAssertTrue(try LogRotate.trimIfOversized(file, maxBytes: 4096, keepBytes: 512))
        let raw = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertEqual(raw, String(repeating: "b", count: 508) + "TAIL")
    }

    func testMissingFileNoThrow() throws {
        XCTAssertFalse(try LogRotate.trimIfOversized(dir + "/nope.log",
                                                     maxBytes: 4096, keepBytes: 512))
    }

    /// R2-2 (прогон №2, замер живьём): на машине 59 МиБ box.log эпохи debug —
    /// десятки мегабайт посещённых доменов в world-readable файле. Прежний
    /// трим оставил бы при апгрейде РОВНО последние 1 МиБ этого добра. wipe:
    /// под колпаком — не трогать; дороже — вытереть ПОЛНОСТЬЮ, оставить только
    /// маркерную строку (оракел «почему файл пустой»)
    func testWipeOversizedLeavesMarkerOnly() throws {
        make(100)
        XCTAssertFalse(try LogRotate.wipeIfOversized(file, maxBytes: 4096),
                       "короче колпака — не трогаем")
        make(1000)
        XCTAssertTrue(try LogRotate.wipeIfOversized(file, maxBytes: 4096))
        let raw = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertLessThan(raw.utf8.count, 400, "только маркерная строка")
        XCTAssertFalse(raw.contains("AHEAD"))
        XCTAssertFalse(raw.contains("l12345678"), "приватное содержимое стёрто целиком")
        XCTAssertTrue(raw.contains("stale"), "маркер для оператора: \(raw)")
        XCTAssertFalse(try LogRotate.wipeIfOversized(dir + "/nope.log", maxBytes: 1))
    }
}
