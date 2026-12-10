import XCTest
@testable import AWGAppRouterKit

/// Логика «укрощения» рестартов ядра: экспоненциальный backoff для bounce
/// (tun мёртв) и watchdog-рестартов, плюс коалесинг структурных рестартов.
/// Чистые типы, время инжектируется — тесты детерминированы.
///
/// Семантика Backoff: allowed = прошло >= current с последнего fire;
/// fire поднимает current на 2*current (с потолком); reset возвращает к base.
final class BackoffTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private func t(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    // MARK: Backoff

    func testFirstFireAllowedImmediately() {
        // до первого события backoff не блокирует: первая реакция быстрая,
        // base задаёт интервал МЕЖДУ событиями
        var b = Backoff(base: 10, ceiling: 300)
        XCTAssertTrue(b.allowed(at: t(0)))
        b.fire(at: t(0))
        XCTAssertFalse(b.allowed(at: t(9.9)))
        XCTAssertTrue(b.allowed(at: t(10)))
    }

    func testDelayDoublesAfterEachFire() {
        // интервалы после каждого fire: base(10), 20, 40, …
        var b = Backoff(base: 10, ceiling: 300)
        b.fire(at: t(10))
        XCTAssertFalse(b.allowed(at: t(19.9)))
        XCTAssertTrue(b.allowed(at: t(20)))
        b.fire(at: t(20))
        XCTAssertFalse(b.allowed(at: t(39.9)))
        XCTAssertTrue(b.allowed(at: t(40)))       // окно 20
        b.fire(at: t(40))
        XCTAssertTrue(b.allowed(at: t(80)))       // окно 40
    }

    func testCeilingRespected() {
        var b = Backoff(base: 10, ceiling: 60)
        var now = t(0)
        for _ in 0..<10 {
            while !b.allowed(at: now) { now = now.addingTimeInterval(1) }
            b.fire(at: now)
        }
        XCTAssertEqual(b.current, 60, "потолок не пробивается")
    }

    func testResetReturnsToBase() {
        var b = Backoff(base: 10, ceiling: 300)
        b.fire(at: t(10))
        XCTAssertEqual(b.current, 10, "первый интервал — база")
        b.fire(at: t(20))
        XCTAssertEqual(b.current, 20)
        b.fire(at: t(40))
        XCTAssertEqual(b.current, 40)
        b.reset()
        XCTAssertEqual(b.current, 10)
        XCTAssertFalse(b.allowed(at: t(49.9)))
        XCTAssertTrue(b.allowed(at: t(50)))
    }

    // MARK: RestartGovernor — коалесинг структурных рестартов

    func testStructuralRestartsCoalesced() {
        var g = RestartGovernor(coalesce: 2)
        XCTAssertTrue(g.structuralRestartAllowed(at: t(0)), "первый — сразу")
        g.structuralRestarted(at: t(0))
        XCTAssertFalse(g.structuralRestartAllowed(at: t(1.9)))
        XCTAssertTrue(g.structuralRestartAllowed(at: t(2)))
    }

    // MARK: RestartGovernor — bounce с экспоненциальной паузой

    func testBounceBackoffDoublesAndResetsOnTunUp() {
        // K-9 (аудит 05.12): пары *Allowed→*Fired заменены единым tryFire —
        // check-then-act через два захвата лока позволял двум очередям
        // (eventQ и applyQ-цепочка) добл-fire-нуть bounce дважды
        var g = RestartGovernor(coalesce: 2)
        XCTAssertTrue(g.tryFireBounce(at: t(0)), "первый bounce не заблокирован")
        XCTAssertFalse(g.tryFireBounce(at: t(0)),
                       "повтор в ту же секунду обязан отказывать (атомарность tryFire)")
        XCTAssertTrue(g.tryFireBounce(at: t(10)), "первое окно — база 10")
        XCTAssertFalse(g.bounce.allowed(at: t(29)))
        XCTAssertTrue(g.tryFireBounce(at: t(30)))     // окно 20
        XCTAssertFalse(g.bounce.allowed(at: t(69)))
        // проверка окна без сайд-эффекта (в прежней последовательности на t70
        // именно не стреляли): read-only через bounce.allowed
        XCTAssertTrue(g.bounce.allowed(at: t(70)))    // окно 40 истекло
        g.tunCameUp(at: t(71))                        // туннель ожил
        XCTAssertTrue(g.tryFireBounce(at: t(71)),     // reset к базе (последний огонь — t30)
                      "после восстановления tun backoff возвращается к базе")
        XCTAssertFalse(g.bounce.allowed(at: t(80)))   // 9 < 10
        XCTAssertTrue(g.bounce.allowed(at: t(81)))    // снова 10, не 80
    }

    func testCrashTryFireAtomic() {
        var g = RestartGovernor()
        XCTAssertTrue(g.tryFireCrashRestart(at: t(0)))
        XCTAssertFalse(g.tryFireCrashRestart(at: t(0)), "двойной вход — один рестарт")
        XCTAssertTrue(g.tryFireCrashRestart(at: t(5)))
    }

    // MARK: RestartGovernor — P-14 (смена сети, потеря связности)

    func testNetworkRestartBackoff() {
        var g = RestartGovernor()
        XCTAssertTrue(g.tryFireNetworkRestart(at: t(0)))
        XCTAssertFalse(g.tryFireNetworkRestart(at: t(1)), "флап сети — один рестарт на окно")
        XCTAssertTrue(g.tryFireNetworkRestart(at: t(5)))      // база 5
        XCTAssertFalse(g.tryFireNetworkRestart(at: t(14)))
        XCTAssertTrue(g.tryFireNetworkRestart(at: t(15)))     // окно 10
    }

    func testConnectivityRestartBackoffAndConfirmReset() {
        // связность: база 30, после второго огня окно 60
        var g = RestartGovernor()
        XCTAssertTrue(g.tryFireConnectivityRestart(at: t(0)))
        XCTAssertFalse(g.tryFireConnectivityRestart(at: t(29)))
        XCTAssertTrue(g.tryFireConnectivityRestart(at: t(30)))
        XCTAssertFalse(g.tryFireConnectivityRestart(at: t(89)))
        // связность подтверждена зондом — backoff связности возвращается к базе
        g.connectivityConfirmed(at: t(90))
        XCTAssertTrue(g.tryFireConnectivityRestart(at: t(90)))
        XCTAssertFalse(g.tryFireConnectivityRestart(at: t(119)))
        XCTAssertTrue(g.tryFireConnectivityRestart(at: t(120)), "снова база 30, не 120")
        // и НЕ трогает сетевой: два огня дали окно 10 с (последний — t(5));
        // при сбросе к базе 5 с оно истекло бы уже на 7-й секунде
        var n = RestartGovernor()
        XCTAssertTrue(n.tryFireNetworkRestart(at: t(0)))           // окно 5
        XCTAssertTrue(n.tryFireNetworkRestart(at: t(5)))           // окно 10
        n.connectivityConfirmed(at: t(12))
        XCTAssertFalse(n.tryFireNetworkRestart(at: t(12)),
                       "подтверждение связности НЕ сбрасывает сетевой backoff: "
                       + "иначе флап сети с периодом 10–30 с не дошёл бы до потолка")
        XCTAssertTrue(n.tryFireNetworkRestart(at: t(15)))          // окно 10 истекло
    }

    /// P-14: сетевой backoff возвращается к базе только после тишины дольше
    /// потолка (60 с); флап чаще потолка продолжает удваивать окно
    func testNetworkBackoffResetsOnlyAfterQuietWindow() {
        var g = RestartGovernor()
        XCTAssertTrue(g.tryFireNetworkRestart(at: t(0)))      // окно 5
        XCTAssertTrue(g.tryFireNetworkRestart(at: t(5)))      // окно 10
        g.networkStable(at: t(20))                            // 15 с тишины < 60
        XCTAssertTrue(g.tryFireNetworkRestart(at: t(20)))     // окно 10 истекло
        XCTAssertFalse(g.tryFireNetworkRestart(at: t(39)),
                       "тишина короче потолка не сбрасывает backoff: окно удвоилось до 20")
        XCTAssertTrue(g.tryFireNetworkRestart(at: t(40)))     // окно 20
        g.networkStable(at: t(105))                           // 65 с тишины > 60
        XCTAssertTrue(g.tryFireNetworkRestart(at: t(105)),
                      "после тишины дольше потолка — снова база 5")
        XCTAssertFalse(g.tryFireNetworkRestart(at: t(109)))   // 4 < 5
        XCTAssertTrue(g.tryFireNetworkRestart(at: t(110)))    // база 5, не 40
    }

    func testNetworkAndConnectivityAreIndependent() {
        var g = RestartGovernor()
        XCTAssertTrue(g.tryFireNetworkRestart(at: t(0)))
        XCTAssertTrue(g.tryFireConnectivityRestart(at: t(0)),
                      "разные причины рестарта не блокируют друг друга")
        XCTAssertFalse(g.tryFireNetworkRestart(at: t(1)))
        XCTAssertFalse(g.tryFireConnectivityRestart(at: t(1)))
    }

    func testCrashBackoffSeparateInstance() {
        // watchdog «box мёртв»: база 5, окна 5 → 10 → 20 → 40 → 60 (потолок)
        var b = Backoff(base: 5, ceiling: 60)
        XCTAssertTrue(b.allowed(at: t(0)))
        b.fire(at: t(0)); XCTAssertTrue(b.allowed(at: t(5)))    // окно 5 (база)
        b.fire(at: t(5)); XCTAssertTrue(b.allowed(at: t(15)))    // окно 10
        b.fire(at: t(15)); XCTAssertTrue(b.allowed(at: t(35)))   // окно 20
        b.fire(at: t(35)); XCTAssertTrue(b.allowed(at: t(75)))   // окно 40
        b.fire(at: t(75)); XCTAssertTrue(b.allowed(at: t(135)))  // окно 60 = потолок
        XCTAssertFalse(b.allowed(at: t(134.9)))
    }
}
