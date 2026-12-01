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

/// LR-27 шаг3: фильтр «это про НАШ туннель?» для PF_ROUTE-событий. macOS
/// шлёт все изменения маршрутов/адресов системы (DHCP, Wi-Fi, awdl…) —
/// будить супервизор на каждое нельзя (риск-реестр плана). Строгость:
/// адресное событие — только точное совпадение с expectedAddr; attach/detach
/// — только utun (других туннельных у нас нет); IFINFO без имени — false,
/// его дедуплицирует резервный таймер.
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

    func testAnnounceOnlyUtunWakes() {
        XCTAssertTrue(RouteEvent.interfaceAttached(index: 30, name: "utun5")
            .matchesTun(expectedAddr: "10.99.99.2/32"))
        XCTAssertTrue(RouteEvent.interfaceDetached(index: 30, name: "utun5")
            .matchesTun(expectedAddr: "10.99.99.2/32"))
        XCTAssertFalse(RouteEvent.interfaceAttached(index: 3, name: "bridge0")
            .matchesTun(expectedAddr: "10.99.99.2/32"), "не туннель — спим")
    }

    func testInterfaceChangedNeverWakesAlone() {
        // у IFINFO нет имени — отличить utun от en0 нельзя; false по строгости
        XCTAssertFalse(RouteEvent.interfaceChanged(index: 27, flags: 0x41)
            .matchesTun(expectedAddr: "10.99.99.2/32"))
    }
}
