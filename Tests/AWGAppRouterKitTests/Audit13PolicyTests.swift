import XCTest
@testable import AWGAppRouterKit

/// Прогон №13 (аудит 05.12): политики, вытащенные из демона в Kit именно
/// ради тестируемости. Класс ошибок, который они сторожат, — «свип по
/// выдуманным именам» (Г-12 из v1.5.0 был мёртв: Foundation пишет temp как
/// «<файл>.sb-…» БЕЗ точки — проверено живьём) и «гейт не там, где гонка».
final class Audit13PolicyTests: XCTestCase {
    // MARK: D-4 / TempSweep

    func testRealFoundationTempNamesAreSwept() {
        // имена реального формата, полученные наблюдением за Data.write
        XCTAssertTrue(TempSweep.isOrphan("config.json.sb-1a2b3c4d-5E6f7A8B"))
        XCTAssertTrue(TempSweep.isOrphan("api.secret.sb-deadbeef-00112233"))
        XCTAssertTrue(TempSweep.isOrphan("dns-routes.json.sb-aaaa0000-11112222"))
        // наш structural-check temp (Supervisor: config.json.check-<UUID>)
        XCTAssertTrue(TempSweep.isOrphan("config.json.check-\(UUID().uuidString)"))
    }

    func testLiveFilesNeverMatch() {
        for live in ["config.json", "servers.json", "lists.json", "apps.json",
                     "api.secret", "mode", "global_choice", "autoconnect",
                     "dns-routes.json", "ctl.key", "diagnostics", "route-debug"] {
            XCTAssertFalse(TempSweep.isOrphan(live), "живой файл \(live) удалён быть не может")
        }
    }

    func testLegacyDotBasesStillSwept() {
        // гигиена прежнего свипа: точечные осколки чужих писателей
        XCTAssertTrue(TempSweep.isOrphan(".config.json.tmp"))
        XCTAssertTrue(TempSweep.isOrphan(".mode.swp"))
    }

    // MARK: B-2 / ApplyGate

    func testOffBlocksEveryDeferredApply() {
        // отложенные apply (коалесинг/hotRetry/bounce-цепочки) не смеют
        // поднимать ядро при выключенной защите — «Выключить полностью»
        // непреодолимо
        XCTAssertFalse(ApplyGate.mayTouchCore(.off))
        XCTAssertTrue(ApplyGate.mayTouchCore(.running))
    }
}
