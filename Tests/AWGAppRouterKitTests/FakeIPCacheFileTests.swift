import XCTest
@testable import AWGAppRouterKit

/// P-12/P-13: заголовок файла кэша ядра (bbolt). Битый файл роняет старт ядра,
/// поэтому демон проверяет его до запуска box'а и удаляет мусор.
final class FakeIPCacheFileTests: XCTestCase {

    private func good() -> Data {
        var d = Data(repeating: 0, count: 64)
        d[16] = 0xED; d[17] = 0xDA; d[18] = 0x0C; d[19] = 0xED   // снято с живого файла
        return d
    }

    func testValidHeader() {
        XCTAssertTrue(FakeIPCacheFile.looksValid(good()))
        XCTAssertTrue(FakeIPCacheFile.looksValid(Data(good().prefix(32))),
                      "ровно 32 байта — ещё валидный заголовок")
    }

    func testGarbageIsRejected() {
        XCTAssertFalse(FakeIPCacheFile.looksValid(Data(repeating: 0, count: 64)))
        XCTAssertFalse(FakeIPCacheFile.looksValid(Data()))
        XCTAssertFalse(FakeIPCacheFile.looksValid(Data(good().prefix(20))),
                       "обрезанный до заголовка файл — не кэш")
        XCTAssertFalse(FakeIPCacheFile.looksValid(Data(good().prefix(31))))
    }

    func testMagicAtWrongOffsetIsRejected() {
        var shifted = Data(repeating: 0, count: 64)
        shifted[0] = 0xED; shifted[1] = 0xDA; shifted[2] = 0x0C; shifted[3] = 0xED
        XCTAssertFalse(FakeIPCacheFile.looksValid(shifted))
    }

    func testPartialMagicIsRejected() {
        var d = good()
        d[19] = 0x00
        XCTAssertFalse(FakeIPCacheFile.looksValid(d))
    }
}
