import XCTest
@testable import AWGAppRouterKit

/// P-14: политика «ядро живо по адресу tun, но не видит сеть». Рестарт —
/// только когда ядро слепое, а машина видит сеть; иначе рестарт не поможет.
final class ConnectivityWatchTests: XCTestCase {

    func testHealthyResetsCounter() {
        var w = ConnectivityWatch(required: 3)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .suspect)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .suspect)
        XCTAssertEqual(w.failures, 2)
        XCTAssertEqual(w.observe(coreOK: true, hostOK: false), .healthy)
        XCTAssertEqual(w.failures, 0)
    }

    /// Провайдер лежит: ядро не видит сеть, но и машина не видит — рестарта нет
    func testNetworkDownNeverRestarts() {
        var w = ConnectivityWatch(required: 3)
        for _ in 0..<10 {
            XCTAssertEqual(w.observe(coreOK: false, hostOK: false), .networkDown)
        }
        XCTAssertEqual(w.failures, 0)
    }

    /// Три подряд сбоя ядра при живой сети машины — рестарт
    func testThreeConsecutiveFailuresRestart() {
        var w = ConnectivityWatch(required: 3)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .suspect)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .suspect)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .restartCore)
        XCTAssertEqual(w.failures, 3)
    }

    /// Сбой проверки машины посреди серии сбрасывает её: одно подтверждение
    /// не должно складываться с двумя старыми
    func testHostFailureResetsStreak() {
        var w = ConnectivityWatch(required: 3)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .suspect)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .suspect)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: false), .networkDown)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .suspect)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .suspect)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .restartCore)
    }

    func testResetStartsOver() {
        var w = ConnectivityWatch(required: 2)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .suspect)
        w.reset()
        XCTAssertEqual(w.failures, 0)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .suspect)
    }

    /// P-17: два подтверждения подряд при живой сети машины — рестарт
    func testDefaultRequiredIsTwo() {
        var w = ConnectivityWatch()
        XCTAssertEqual(w.required, 2)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .suspect)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .restartCore)
    }

    func testRequiredClampedToOne() {
        var w = ConnectivityWatch(required: 0)
        XCTAssertEqual(w.required, 1)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .restartCore)
    }

    // MARK: - P-16: ядро видит сеть, если отвечает direct ИЛИ живой туннель

    func testCoreSeesNetworkTruthTable() {
        XCTAssertTrue(ConnectivityWatch.coreSeesNetwork(directOK: true, anyEndpointAlive: false))
        XCTAssertTrue(ConnectivityWatch.coreSeesNetwork(directOK: false, anyEndpointAlive: true))
        XCTAssertTrue(ConnectivityWatch.coreSeesNetwork(directOK: true, anyEndpointAlive: true))
        XCTAssertFalse(ConnectivityWatch.coreSeesNetwork(directOK: false, anyEndpointAlive: false))
    }

    /// Срыв пробы direct при живом туннеле (цель недоступна или медленная) не
    /// копит серию: десять срывов подряд — ни одного рестарта (живой лог 11.12:
    /// 8 срывов из 19 попыток, три рестарта рабочего ядра за 10 минут)
    func testFlakyDirectWithAliveTunnelNeverRestarts() {
        var w = ConnectivityWatch(required: 3)
        for _ in 0..<10 {
            let sees = ConnectivityWatch.coreSeesNetwork(directOK: false, anyEndpointAlive: true)
            XCTAssertEqual(w.observe(coreOK: sees, hostOK: true), .healthy)
        }
        XCTAssertEqual(w.failures, 0)
    }

    /// Настоящая слепота: и direct молчит, и туннель мёртв, а машина сеть
    /// видит — рестарт по трём подтверждениям (сценарий P-14 после смены сети)
    func testBlindCoreWithDeadTunnelStillRestarts() {
        var w = ConnectivityWatch(required: 3)
        let sees = ConnectivityWatch.coreSeesNetwork(directOK: false, anyEndpointAlive: false)
        XCTAssertEqual(w.observe(coreOK: sees, hostOK: true), .suspect)
        XCTAssertEqual(w.observe(coreOK: sees, hostOK: true), .suspect)
        XCTAssertEqual(w.observe(coreOK: sees, hostOK: true), .restartCore)
    }
}
