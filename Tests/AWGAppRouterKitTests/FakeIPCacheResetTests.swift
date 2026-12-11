import XCTest
@testable import AWGAppRouterKit

/// P-13: таблица шагов сброса fake-IP DNS-кэша (кнопка в «Диагностике»).
/// Сброс обязан пройти по всем трём слоям: файл кэша ядра, живой стор в
/// памяти ядра (только рестартом) и системный DNS-кэш macOS.
final class FakeIPCacheResetTests: XCTestCase {

    func testRunningCoreRestartsAroundFileDeletion() {
        XCTAssertEqual(FakeIPCacheReset.steps(coreRunning: true),
                       [.stopCore, .deleteCacheFile, .startCore, .flushSystemDNS])
    }

    /// «Выключить полностью»: ядро не трогаем вовсе — ни снимать, ни поднимать
    /// (политика «off не будит ядро ни от чего»).
    func testOffCoreNeverTouchesCore() {
        let steps = FakeIPCacheReset.steps(coreRunning: false)
        XCTAssertEqual(steps, [.deleteCacheFile, .flushSystemDNS])
        XCTAssertFalse(steps.contains(.stopCore))
        XCTAssertFalse(steps.contains(.startCore))
    }

    /// Файл удаляем ПОСЛЕ остановки ядра и ДО старта нового: живой box держит
    /// файл открытым (писал бы в отвязанный inode), а новый обязан стартовать
    /// с пустым стором.
    func testFileDeletedBetweenStopAndStart() throws {
        let s = FakeIPCacheReset.steps(coreRunning: true)
        let stop = try XCTUnwrap(s.firstIndex(of: .stopCore))
        let del = try XCTUnwrap(s.firstIndex(of: .deleteCacheFile))
        let start = try XCTUnwrap(s.firstIndex(of: .startCore))
        XCTAssertLessThan(stop, del)
        XCTAssertLessThan(del, start)
    }

    /// Системный кэш сбрасываем последним и всегда — иначе getaddrinfo-
    /// приложения ещё TTL отдавали бы старые fake-адреса.
    func testSystemFlushIsAlwaysLastAndFileAlwaysDeleted() {
        for running in [true, false] {
            let steps = FakeIPCacheReset.steps(coreRunning: running)
            XCTAssertEqual(steps.last, .flushSystemDNS)
            XCTAssertTrue(steps.contains(.deleteCacheFile))
        }
    }

    /// P-14: стор переживает только чистое снятие ядра — иначе указатель
    /// пула на диске отстаёт и занятые адреса разойдутся чужим доменам.
    func testStoreSurvivesOnlyGracefulStop() {
        XCTAssertFalse(FakeIPCacheReset.mustResetStore(.graceful))
        XCTAssertTrue(FakeIPCacheReset.mustResetStore(.killed))
        XCTAssertTrue(FakeIPCacheReset.mustResetStore(.crashed))
        XCTAssertTrue(FakeIPCacheReset.storeResetNote(.killed).contains("сигналом"))
        XCTAssertTrue(FakeIPCacheReset.storeResetNote(.crashed).contains("упало"))
    }

    func testSummaryTellsWhatHappened() {
        let on = FakeIPCacheReset.summary(coreRunning: true, fileExisted: true)
        XCTAssertTrue(on.contains("удалён"), on)
        XCTAssertTrue(on.contains("перезапущено"), on)
        XCTAssertTrue(on.contains("системный DNS-кэш сброшен"), on)

        let off = FakeIPCacheReset.summary(coreRunning: false, fileExisted: false)
        XCTAssertTrue(off.contains("не было"), off)
        XCTAssertTrue(off.contains("ядро выключено"), off)
        XCTAssertFalse(off.contains("перезапущено"), off)
        XCTAssertTrue(off.contains("системный DNS-кэш сброшен"), off)
    }
}
