import XCTest
@testable import AWGAppRouterKit

/// Снимок для списков (шаг GUI/XPC): демон публикует фактический выбор
/// селекторов list-<i> так же, как для приложений — GUI рисует «куда едет
/// список сейчас», а не «что мы ему вчера велели».
final class ListRouteStateTests: XCTestCase {

    func testEncodeDecodeRoundTrip() throws {
        let s = DaemonState(listRoutes: [
            ListRouteState(name: "Работа", selector: "list-0", desired: "srv-1",
                           actual: "srv-1", carrying: true),
            ListRouteState(name: "Офис", selector: "list-1", desired: "direct",
                           actual: "direct", carrying: false),
        ])
        let d = try JSONDecoder().decode(DaemonState.self,
                                         from: try JSONEncoder().encode(s))
        XCTAssertEqual(d.listRoutes.count, 2)
        XCTAssertEqual(d.listRoutes[0].name, "Работа")
        XCTAssertEqual(d.listRoutes[1].actual, "direct")
    }

    /// старый демон (v16) шлёт снимок без listRoutes — декодится пустым,
    /// GUI просто не покажет колонку (баннер «устарел» отдельный механизм)
    func testOldSnapshotWithoutListRoutesDecodesEmpty() throws {
        let json = #"{"generation":1,"bootID":"b","mode":"running","boxRunning":true,"tunUp":false,"sealed":false,"lastError":"","servers":[],"appRoutes":[],"autostartConnect":false,"daemonVersion":"1.1.1","globalChoice":"direct","globalActual":"direct"}"#
        let d = try JSONDecoder().decode(DaemonState.self, from: Data(json.utf8))
        XCTAssertTrue(d.listRoutes.isEmpty)
    }

    /// смена фактического маршрута списка обязана менять fingerprint — иначе
    /// publish «неизменного» снимка не дойдёт до GUI (демон дергает пуш по diff)
    func testFingerprintTracksListActual() {
        let a = DaemonState(listRoutes: [ListRouteState(name: "L", selector: "list-0",
                                                        desired: "srv-1", actual: "srv-1",
                                                        carrying: true)])
        let b = DaemonState(listRoutes: [ListRouteState(name: "L", selector: "list-0",
                                                        desired: "srv-1", actual: "block",
                                                        carrying: false)])
        XCTAssertNotEqual(a.fingerprint, b.fingerprint)
    }

    /// desired ≠ actual — GUI подсветит «применяется»; перенос поля желаемого
    /// из демона, а не из Store: расхождение видно пользователю честно
    func testPendingDetectedFromSnapshotAlone() {
        let s = DaemonState(listRoutes: [ListRouteState(name: "L", selector: "list-0",
                                                        desired: "srv-2", actual: "srv-1",
                                                        carrying: true)])
        XCTAssertEqual(s.listRoutes[0].pending, true)
        let done = DaemonState(listRoutes: [ListRouteState(name: "L", selector: "list-0",
                                                           desired: "srv-2", actual: "srv-2",
                                                           carrying: true)])
        XCTAssertEqual(done.listRoutes[0].pending, false)
    }
}
