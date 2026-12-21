import XCTest
@testable import AWGAppRouterKit

/// P-15: политика «ядро живо, туннель мёртв» и отдельный backoff рестартов
/// по туннелю (сбрасывается только ожившим эндпоинтом).
final class EndpointWatchTests: XCTestCase {

    private func t(_ s: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_000_000 + s) }

    func testHealthyResetsCounter() {
        var w = EndpointWatch(required: 3)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .suspect)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .suspect)
        XCTAssertEqual(w.failures, 2)
        XCTAssertEqual(w.observe(alive: true, coreOK: true), .healthy)
        XCTAssertEqual(w.failures, 0)
    }

    /// Интернет лежит: туннель мёртв, но и ядро не видит сеть — рестарта нет
    func testCoreDownNeverRestarts() {
        var w = EndpointWatch(required: 3)
        for _ in 0..<10 {
            XCTAssertEqual(w.observe(alive: false, coreOK: false), .networkDown)
        }
        XCTAssertEqual(w.failures, 0)
    }

    /// Три подряд сбоя туннеля при живом ядре — рестарт
    func testThreeConsecutiveFailuresRestart() {
        var w = EndpointWatch(required: 3)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .suspect)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .suspect)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .restartCore)
        XCTAssertEqual(w.failures, 3)
    }

    /// Слепое ядро посреди серии сбрасывает её: одно подтверждение не должно
    /// складываться с двумя старыми
    func testCoreFailureResetsStreak() {
        var w = EndpointWatch(required: 3)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .suspect)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .suspect)
        XCTAssertEqual(w.observe(alive: false, coreOK: false), .networkDown)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .suspect)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .suspect)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .restartCore)
    }

    func testResetStartsOver() {
        var w = EndpointWatch(required: 2)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .suspect)
        w.reset()
        XCTAssertEqual(w.failures, 0)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .suspect)
    }

    /// P-17: два подтверждения подряд при живом ядре — рестарт
    func testDefaultRequiredIsTwo() {
        var w = EndpointWatch()
        XCTAssertEqual(w.required, 2)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .suspect)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .restartCore)
    }

    func testRequiredClampedToOne() {
        var w = EndpointWatch(required: 0)
        XCTAssertEqual(w.required, 1)
        XCTAssertEqual(w.observe(alive: false, coreOK: true), .restartCore)
    }

    // MARK: RestartGovernor — backoff рестартов по туннелю

    func testEndpointBackoffGrowsAndResetsOnlyByEndpoint() {
        let g = RestartGovernor()
        XCTAssertTrue(g.tryFireEndpointRestart(at: t(0)))
        XCTAssertFalse(g.tryFireEndpointRestart(at: t(29)))
        XCTAssertTrue(g.tryFireEndpointRestart(at: t(30)))
        XCTAssertFalse(g.tryFireEndpointRestart(at: t(89)))
        // здоровый зонд ядра backoff туннеля НЕ сбрасывает
        g.connectivityConfirmed(at: t(45))
        XCTAssertFalse(g.tryFireEndpointRestart(at: t(89)))
        XCTAssertTrue(g.tryFireEndpointRestart(at: t(90)))
        // а оживший эндпоинт — сбрасывает
        g.endpointConfirmed(at: t(95))
        XCTAssertFalse(g.tryFireEndpointRestart(at: t(119)))
        XCTAssertTrue(g.tryFireEndpointRestart(at: t(120)), "снова база 30, не 120")
    }

    func testEndpointBackoffIndependentFromConnectivity() {
        let g = RestartGovernor()
        XCTAssertTrue(g.tryFireConnectivityRestart(at: t(0)))
        XCTAssertTrue(g.tryFireEndpointRestart(at: t(0)))
        XCTAssertFalse(g.tryFireConnectivityRestart(at: t(10)))
        XCTAssertFalse(g.tryFireEndpointRestart(at: t(10)))
    }
}
