import XCTest
@testable import AWGAppRouterKit

/// P-17 (21.12): «сеть пропала и вернулась». Сравнение отпечатков такого не
/// видит — маршрут может вернуться тем же (тот же интерфейс, адрес, шлюз), а
/// сокеты ядра остаются на мёртвой сети: рукопожатие AWG само не поднималось.
final class NetworkReturnWatchTests: XCTestCase {

    func testSteadyNetworkIsUnchanged() {
        var w = NetworkReturnWatch()
        XCTAssertEqual(w.observe(fingerprint: "en8/192.168.1.46/192.168.1.1"), .unchanged)
        XCTAssertEqual(w.observe(fingerprint: "en8/192.168.1.46/192.168.1.1"), .unchanged)
        XCTAssertFalse(w.wasLost)
    }

    func testLossThenReturnOfSameNetwork() {
        var w = NetworkReturnWatch()
        XCTAssertEqual(w.observe(fingerprint: "en8/192.168.1.46/192.168.1.1"), .unchanged)
        XCTAssertEqual(w.observe(fingerprint: nil), .lost)
        XCTAssertTrue(w.wasLost)
        // вернулся ТОТ ЖЕ состав — событие всё равно возврата
        XCTAssertEqual(w.observe(fingerprint: "en8/192.168.1.46/192.168.1.1"), .returned)
        XCTAssertFalse(w.wasLost)
        XCTAssertEqual(w.observe(fingerprint: "en8/192.168.1.46/192.168.1.1"), .unchanged)
    }

    func testEmptyFingerprintCountsAsLost() {
        var w = NetworkReturnWatch()
        XCTAssertEqual(w.observe(fingerprint: ""), .lost)
        XCTAssertEqual(w.observe(fingerprint: nil), .lost)
        XCTAssertEqual(w.observe(fingerprint: "en0/10.0.0.5/10.0.0.1"), .returned)
    }

    func testRepeatedLossDoesNotStack() {
        var w = NetworkReturnWatch()
        XCTAssertEqual(w.observe(fingerprint: nil), .lost)
        XCTAssertEqual(w.observe(fingerprint: nil), .lost)
        XCTAssertEqual(w.observe(fingerprint: "en8/192.168.1.46/192.168.1.1"), .returned)
        XCTAssertEqual(w.observe(fingerprint: nil), .lost)
    }
}
