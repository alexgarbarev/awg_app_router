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

    // F-1 (ревью 23.12): при зависшей пробе слот nextConnProbe не двигался и
    // лёгкий тик крутился раз в секунду (probeLaneDelay отдаёт 1, когда слот
    // просрочен). Retry — на degraded-рельсе, но не позже watchdog-момента,
    // чтобы сброс зависшей пробы не ждал следующего округления.

    func testProbeRetryIsDegradedCadence() {
        let t = Date()
        XCTAssertEqual(SupervisorSchedule.probeRetryDelay(started: t,
                                                           now: t.addingTimeInterval(12)),
                       SupervisorSchedule.probeDegraded)
    }

    func testProbeRetryShrinksNearWatchdog() {
        let t = Date()
        // до watchdog-момента осталось 2 с — дольше ждать нельзя
        XCTAssertEqual(SupervisorSchedule.probeRetryDelay(
            started: t, now: t.addingTimeInterval(SupervisorSchedule.probeStuckTimeout - 2)), 2)
        // никогда не ноль (защита от busy-loop при просроченном watchdog)
        XCTAssertEqual(SupervisorSchedule.probeRetryDelay(
            started: t, now: t.addingTimeInterval(SupervisorSchedule.probeStuckTimeout + 5)), 1)
    }

    func testProbeStuckTimeoutIsWatchdogValue() {
        // демонаский сторож («не вернулась за N с») обязан брать N отсюда,
        // иначе retry-математика разъедется с реальным сбросом
        XCTAssertEqual(SupervisorSchedule.probeStuckTimeout, 90)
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

/// P-17 (21.12): проба связности — собственный быстрый рельс. Полный тик
/// остаётся 30 с (тяжёлые гейты), а «туннель умер» должно доходить до иконки
/// за секунды, а не за 30–40.
final class ProbeScheduleTests: XCTestCase {
    func testHealthyProbeIsFast() {
        XCTAssertEqual(SupervisorSchedule.probeInterval(healthy: true), 10)
        XCTAssertEqual(SupervisorSchedule.probeInterval(healthy: false), 5)
        XCTAssertLessThan(SupervisorSchedule.probeInterval(healthy: true),
                          SupervisorSchedule.nextInterval(mode: .running, tunUp: true,
                                                          bouncePending: false))
    }
}

/// LR-27 шаг3: фильтр «это про НАШ туннель?» для PF_ROUTE-событий. macOS
/// шлёт все изменения маршрутов/адресов системы (DHCP, Wi-Fi, awdl…) —
/// будить супервизор на каждое нельзя (риск-реестр плана). Строгость:
/// адресное событие — только точное совпадение с expectedAddr; IFINFO без
/// имени — false, его дедуплицирует резервный таймер. Attach/detach ветки
/// НЕТ (решение ревью LR-27 G-3/G-4): 0x10 в публичном SDK — RTM_DELMADDR,
/// announce-layout неподтвердим; смерть tun будит нас RTM_DELADDR адреса.
final class RouteTunFilterTests: XCTestCase {
    func testAddressEventMatchesOnlyOurAddress() {
        let e = RouteEvent.newAddress(index: 27, name: "utun4",
                                      addresses: ["10.99.99.2", "255.255.255.255"])
        XCTAssertTrue(e.matchesTun(expectedAddr: "10.99.99.2/32"))
        XCTAssertFalse(e.matchesTun(expectedAddr: "10.99.99.3/32"),
                       "чужой адрес туннеля будить не должен")
        XCTAssertFalse(e.matchesTun(expectedAddr: nil), "не знаем адрес — спим")
        let d = RouteEvent.delAddress(index: 27, name: "utun4", addresses: ["10.99.99.2"])
        XCTAssertTrue(d.matchesTun(expectedAddr: "10.99.99.2/32"))
    }

    func testAddressOfOtherInterfaceWithOurIPStillWakes() {
        // строгость по плану — адресная ветка смотрит на адрес, а не на имя:
        // редкий роуминг того же IP на en0 дедуплицирует tunUp() в тике
        let e = RouteEvent.newAddress(index: 1, name: "en0", addresses: ["10.99.99.2"])
        XCTAssertTrue(e.matchesTun(expectedAddr: "10.99.99.2/32"))
    }

    func testInterfaceChangedNeverWakesAlone() {
        // у IFINFO нет имени — отличить utun от en0 нельзя; false по строгости
        XCTAssertFalse(RouteEvent.interfaceChanged(index: 27, flags: 0x41)
            .matchesTun(expectedAddr: "10.99.99.2/32"))
    }
}

/// R-1 (ревью PR #1): повтор неудачного снятия перехвата DNS — нарастающая
/// пауза с потолком 60 с. Серия сбрасывается, как только снятие удалось.
final class RemovalRetryBackoffTests: XCTestCase {
    func testBackoffGrowsAndCaps() {
        XCTAssertEqual(SupervisorSchedule.removalRetryDelay(attempt: 0), 5)
        XCTAssertEqual(SupervisorSchedule.removalRetryDelay(attempt: 1), 10)
        XCTAssertEqual(SupervisorSchedule.removalRetryDelay(attempt: 2), 20)
        XCTAssertEqual(SupervisorSchedule.removalRetryDelay(attempt: 3), 40)
        XCTAssertEqual(SupervisorSchedule.removalRetryDelay(attempt: 4), 60)
        // потолок держится на любой длине серии и не переполняется
        XCTAssertEqual(SupervisorSchedule.removalRetryDelay(attempt: 50), 60)
        XCTAssertEqual(SupervisorSchedule.removalRetryDelay(attempt: 10_000), 60)
        XCTAssertEqual(SupervisorSchedule.removalRetryDelay(attempt: -1), 5)
    }
}
