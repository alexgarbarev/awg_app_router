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
        let t = Date()
        XCTAssertEqual(w.observe(fingerprint: "en8/192.168.1.46/192.168.1.1", now: t), .unchanged)
        XCTAssertEqual(w.observe(fingerprint: nil, now: t.addingTimeInterval(1)), .lost)
        XCTAssertTrue(w.wasLost)
        // вернулся ТОТ ЖЕ состав, но потеря глубокая (≥ minLoss) — событие возврата
        XCTAssertEqual(w.observe(fingerprint: "en8/192.168.1.46/192.168.1.1",
                                   now: t.addingTimeInterval(30)), .returned)
        XCTAssertFalse(w.wasLost)
        XCTAssertEqual(w.observe(fingerprint: "en8/192.168.1.46/192.168.1.1",
                                   now: t.addingTimeInterval(60)), .unchanged)
    }

    func testEmptyFingerprintCountsAsLost() {
        var w = NetworkReturnWatch()
        let t = Date()
        XCTAssertEqual(w.observe(fingerprint: "", now: t), .lost)
        XCTAssertEqual(w.observe(fingerprint: nil, now: t.addingTimeInterval(1)), .lost)
        XCTAssertEqual(w.observe(fingerprint: "en0/10.0.0.5/10.0.0.1",
                                   now: t.addingTimeInterval(20)), .returned)
    }

    func testRepeatedLossDoesNotStack() {
        var w = NetworkReturnWatch()
        let t = Date()
        XCTAssertEqual(w.observe(fingerprint: nil, now: t.addingTimeInterval(0)), .lost)
        XCTAssertEqual(w.observe(fingerprint: nil, now: t.addingTimeInterval(20)), .lost)
        XCTAssertEqual(w.observe(fingerprint: "en8/192.168.1.46/192.168.1.1",
                                   now: t.addingTimeInterval(40)), .returned)
        XCTAssertEqual(w.observe(fingerprint: nil, now: t.addingTimeInterval(80)), .lost)
    }

    // F-2 (ревью 23.12): мимолётный nil — не авария. DHCP-renew/роуминг Wi-Fi
    // дают DELADDR→NEWADDR за секунды: отпечаток на долю секунды стал nil,
    // следующее наблюдение — тот же fp. Прежнее оружие (любой nil → .lost → возврат
    // ⇒ .returned) перезапускало ЖИВОЕ ядро и рвало все сессии на ровном месте.
    // Возврат считается событием только если потеря продлилась ≥ minLoss.

    func testBriefBlipDoesNotTriggerRestart() {
        var w = NetworkReturnWatch()
        let t = Date()
        let fp = "en8/192.168.1.46/192.168.1.1"
        XCTAssertEqual(w.observe(fingerprint: fp, now: t), .unchanged)
        // штатная потеря — сигнал остаётся виден (для лога/сетевой логики демона)
        XCTAssertEqual(w.observe(fingerprint: nil, now: t.addingTimeInterval(1)), .lost)
        // вернулась через 3 с (< minLoss 15 с) — это штатный DHCP-renew, НЕ рестарт
        XCTAssertEqual(w.observe(fingerprint: fp, now: t.addingTimeInterval(4)), .unchanged)
        XCTAssertFalse(w.wasLost)   // оружие снято
        XCTAssertEqual(w.observe(fingerprint: fp, now: t.addingTimeInterval(30)), .unchanged)
    }

    func testSustainedLossTriggersReturn() {
        var w = NetworkReturnWatch()
        let t = Date()
        XCTAssertEqual(w.observe(fingerprint: "en8/1.2.3.4/1.2.3.1", now: t), .unchanged)
        XCTAssertEqual(w.observe(fingerprint: nil, now: t.addingTimeInterval(1)), .lost)
        // потеря глубокая: nil держится, возврат позже minLoss от ПЕРВОЙ потери
        XCTAssertEqual(w.observe(fingerprint: nil, now: t.addingTimeInterval(10)), .lost)
        XCTAssertEqual(w.observe(fingerprint: "en8/1.2.3.4/1.2.3.1",
                                   now: t.addingTimeInterval(17)), .returned)
    }

    func testBlipThenRealLosesRearms() {
        var w = NetworkReturnWatch()
        let t = Date()
        XCTAssertEqual(w.observe(fingerprint: nil, now: t), .lost)
        XCTAssertEqual(w.observe(fingerprint: "en0/10.0.0.5/10.0.0.1",
                                   now: t.addingTimeInterval(5)), .unchanged)  // blip
        // настоящая потеря после blip — отсчёт заново, с этого момента
        XCTAssertEqual(w.observe(fingerprint: nil, now: t.addingTimeInterval(10)), .lost)
        XCTAssertEqual(w.observe(fingerprint: "en0/10.0.0.5/10.0.0.1",
                                   now: t.addingTimeInterval(20)), .unchanged)  // 10 < 15
        XCTAssertEqual(w.observe(fingerprint: nil, now: t.addingTimeInterval(30)), .lost)
        XCTAssertEqual(w.observe(fingerprint: "en0/10.0.0.5/10.0.0.1",
                                   now: t.addingTimeInterval(46)), .returned)   // 16 ≥ 15
    }

    func testMinLossIsConfigurable() {
        var w = NetworkReturnWatch(minLoss: 60)
        let t = Date()
        XCTAssertEqual(w.observe(fingerprint: "en8/1.1.1.1/1.1.1.9", now: t), .unchanged)
        XCTAssertEqual(w.observe(fingerprint: nil, now: t.addingTimeInterval(1)), .lost)
        // 20 с < minLoss=60 — blip, не рестарт
        XCTAssertEqual(w.observe(fingerprint: "en8/1.1.1.1/1.1.1.9",
                                   now: t.addingTimeInterval(21)), .unchanged)
    }
}
