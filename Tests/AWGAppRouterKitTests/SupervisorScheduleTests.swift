import XCTest
@testable import AWGAppRouterKit

/// LR-27 (событийная модель, шаг 5 плана docs/plan-event-model.md): единственный
/// остаток поллинга — one-shot таймер с политикой интервала. Таблица — из
/// мотивационной части плана (86 400 пробуждений/сутки → ~3 000 + событийные
/// всплески). TunnelMode у нас два case («recovering» — это running+tun-down),
/// поэтому «ожидание bounce» — отдельный флаг, а не режим.
final class SupervisorScheduleTests: XCTestCase {
    func testOffIsJustDriftWatch() {
        // в off вся работа — только XPC-команды; таймер — consistency-дрейф
        XCTAssertEqual(SupervisorSchedule.nextInterval(mode: .off, tunUp: false,
                                                       bouncePending: false), 300)
    }

    func testRunningTunUpIsSlowHeartbeat() {
        // dns-check 300 с / addr-refresh 60 с остаются gates внутри тика
        XCTAssertEqual(SupervisorSchedule.nextInterval(mode: .running, tunUp: true,
                                                       bouncePending: false), 30)
    }

    func testTunDownReactsWithKernelStartSpeed() {
        // ядро может подняться в любую секунду; «recovering» = running+tun-down
        XCTAssertEqual(SupervisorSchedule.nextInterval(mode: .running, tunUp: false,
                                                       bouncePending: false), 5)
    }

    func testBouncePendingTicksFastButNotBusy() {
        // bounce backoff уже посчитал паузу — тик нужен СРАЗУ по факту
        // события, но не нулём: застрявший флаг не должен разогнать busy-loop
        XCTAssertEqual(SupervisorSchedule.nextInterval(mode: .off, tunUp: true,
                                                       bouncePending: true), 1)
        XCTAssertEqual(SupervisorSchedule.nextInterval(mode: .running, tunUp: false,
                                                       bouncePending: true), 1)
        XCTAssertGreaterThan(SupervisorSchedule.nextInterval(mode: .running, tunUp: true,
                                                             bouncePending: true), 0)
    }
}
