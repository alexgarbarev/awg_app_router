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

    func testRequiredClampedToOne() {
        var w = ConnectivityWatch(required: 0)
        XCTAssertEqual(w.required, 1)
        XCTAssertEqual(w.observe(coreOK: false, hostOK: true), .restartCore)
    }
}
