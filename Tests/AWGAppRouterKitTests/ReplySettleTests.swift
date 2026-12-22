import XCTest
@testable import AWGAppRouterKit

/// Триаж точечного ревью 30.11: честность XPC-ответов и ожиданий GUI.
/// F-2: режим для пуша НИКОГДА не угадываем; F-7: ожидание глобального
/// переключения не должно висеть 25 с на уже удалённую цель.
final class ReplySettleTests: XCTestCase {
    private func state(actual: String, mode: TunnelMode = .running, tun: Bool = true,
                       sealed: Bool = false, servers: [ServerState] = []) -> DaemonState {
        DaemonState(mode: mode, tunUp: tun, sealed: sealed, servers: servers,
                    globalActual: actual)
    }
    private func srv(_ id: String, _ phase: ServerPhase, enabled: Bool = true) -> ServerState {
        ServerState(id: id, name: id, enabled: enabled, phase: phase)
    }

    // MARK: GlobalSettle — прежняя семантика сохранена

    func testSettleNilNever() {
        XCTAssertFalse(GlobalSettle.settled(choice: "direct", DaemonState(), false))
    }
    func testSettleDirectHappy() {
        XCTAssertTrue(GlobalSettle.settled(choice: "direct", state(actual: "direct"), false))
        XCTAssertFalse(GlobalSettle.settled(choice: "direct", state(actual: "srv-1"), false))
        XCTAssertFalse(GlobalSettle.settled(choice: "direct",
                                            state(actual: "direct", tun: false), false))
        XCTAssertFalse(GlobalSettle.settled(choice: "direct",
                                            state(actual: "direct", sealed: true), false))
        XCTAssertTrue(GlobalSettle.settled(choice: "direct",
                                           state(actual: "direct", mode: .off), false))
    }
    func testSettleServer() {
        let up = state(actual: "srv-1", servers: [srv("srv-1", .up)])
        XCTAssertTrue(GlobalSettle.settled(choice: "srv-1", up, false))
        XCTAssertFalse(GlobalSettle.settled(choice: "srv-1",
                                            state(actual: "srv-1", servers: [srv("srv-1", .starting)]), false))
        XCTAssertFalse(GlobalSettle.settled(choice: "srv-1",
                                            state(actual: "srv-1", tun: false, servers: [srv("srv-1", .up)]), false))
        // выключенный сервер: цель — само молчание, live ждать не нужно
        XCTAssertTrue(GlobalSettle.settled(choice: "srv-1",
                                           state(actual: "srv-1", tun: false,
                                                 servers: [srv("srv-1", .down, enabled: false)]), false))
    }

    // MARK: F-7 — цель удалена из GUI и из снимка: ждать нечего, это терминал

    func testSettleTargetGoneIsTerminal() {
        let s = state(actual: "block", servers: [srv("srv-1", .up)])
        XCTAssertTrue(GlobalSettle.settled(choice: "srv-9", s, true),
                      "удалённая цель + block = финал, не 25-секундный спиннер")
        XCTAssertTrue(GlobalSettle.settled(choice: "srv-9",
                                           state(actual: "", servers: []), true))
        // демон ещё не догнал удаление (сервер в снимке) — рановато рапортовать
        XCTAssertFalse(GlobalSettle.settled(choice: "srv-1",
                                            state(actual: "block", servers: [srv("srv-1", .up)]), true))
        XCTAssertFalse(GlobalSettle.settled(choice: "direct", state(actual: "block"), false))
    }

    // MARK: F-2 — режим пуша не угадываем

    func testConnectSyncNeverGuesses() {
        XCTAssertEqual(ConnectSync.decide(mode: nil), .pullFirst,
                       "нет снимка — сначала pull; дефолт .running поднимал ядро из off (F-7 класс)")
        XCTAssertEqual(ConnectSync.decide(mode: .off), .saveOnly,
                       "демон в off: правки сохраняем, ядро НЕ будим без «Включить защиту»")
        XCTAssertEqual(ConnectSync.decide(mode: .running), .apply)
    }

    // MARK: ApplyResult — ok означает «применено/сохранено», не «вызвано»

    func testApplyResultSemantics() {
        XCTAssertTrue(ApplyResult.ok("готово").ok)
        XCTAssertFalse(ApplyResult.fail("конфиг: ядро отвергло").ok)
        XCTAssertEqual(ApplyResult.fail("е").msg, "е")
    }

    // MARK: StaleError — «конфиг: …» не должен переживать успешное применение

    func testStaleApplyErrorsClearedOnSuccess() {
        // applied/event-family: относятся к ПОСЛЕДНЕЙ попытке или прошлому
        // крашу — успешное применение значит ядро снова работает
        XCTAssertEqual(StaleError.clearedAfterSuccess("конфиг: Error Domain=… ядро отвергло"), "")
        XCTAssertEqual(StaleError.clearedAfterSuccess("не могу разложить конфиг"), "")
        XCTAssertEqual(StaleError.clearedAfterSuccess("ядро не отвечает на управляющий API"), "")
        XCTAssertEqual(StaleError.clearedAfterSuccess("box exited rc=1"), "")
        XCTAssertEqual(StaleError.clearedAfterSuccess("spawn box: отказ"), "")
        // F-16 (ревью-раунд 3): partial-reject текст — тоже событийный,
        // не должен залипать — раньше не совпадал ни с одним префиксом
        XCTAssertEqual(StaleError.clearedAfterSuccess("ядро приняло не все селекторы (1/2)"), "")
        XCTAssertEqual(StaleError.clearedAfterSuccess("ядро не приняло переключение селекторов (отказ API)"), "")
        // R-1 (ревью 16.12): отказ hot-DNS свапа — событийный текст конкретной
        // попытки, до фикса залипал. Текст берётся из EventErrors — той же
        // константы, которой пишет Supervisor (R-3: литералы в двух модулях
        // расходились молча). Сообщения связности P-14/P-15 сюда не входят
        // намеренно — их снимает состояние мира, см. ниже.
        XCTAssertEqual(StaleError.clearedAfterSuccess(
            EventErrors.dnsRolesNotDelivered + ": app-1, app-3 — трафик уже direct…"), "")
        // perma-family: живут в текущем состоянии мира, успех apply их не отменяет
        XCTAssertEqual(StaleError.clearedAfterSuccess("битый conf: «А»"), "битый conf: «А»")
        XCTAssertEqual(StaleError.clearedAfterSuccess("не разрешился эндпоинт: h"),
                       "не разрешился эндпоинт: h")
        XCTAssertEqual(StaleError.clearedAfterSuccess(""), "")
    }

    // MARK: F-15/F-22 — ошибка, написанная в том же вызове, успехом не снимается

    func testFreshErrorFromSameCallSurvivesSuccess() {
        // hot-select вернул ok, но в этом же вызове написал честный отказ API
        let fresh = "ядро не приняло переключение селекторов (отказ API)"
        XCTAssertEqual(StaleError.clearedAfterSuccess(fresh, touchedDuringApply: true), fresh)
        let partial = "ядро приняло не все селекторы (1/2)"
        XCTAssertEqual(StaleError.clearedAfterSuccess(partial, touchedDuringApply: true), partial)
    }

    func testStaleErrorFromBeforeCallIsClearedOnSuccess() {
        // inner ничего не писал → висит хвост ПРОШЛОЙ попытки → снимается
        let stale = "конфиг: ядро отвергло"
        XCTAssertEqual(StaleError.clearedAfterSuccess(stale, touchedDuringApply: false), "")
        // и перма-хвост не трогается
        XCTAssertEqual(StaleError.clearedAfterSuccess("битый conf: «А»", touchedDuringApply: false),
                       "битый conf: «А»")
    }

    func testIdenticalRepeatedRejectIsNotStale() {
        // F-22 (ревью-раунд 4): повторный hot-select пишет ТОТ ЖЕ текст отказа —
        // строковое сравнение current==before считало его stale и стирало:
        // чётные повторы отказа показывали тихое «всё хорошо». Recognition
        // идёт по факту записи (версия-счётчик), не по тексту.
        let same = "ядро не приняло переключение селекторов (отказ API)"
        XCTAssertEqual(StaleError.clearedAfterSuccess(same, touchedDuringApply: true), same)
        // тот же текст, но inner его НЕ писал (залипший хвост) — снимается
        XCTAssertEqual(StaleError.clearedAfterSuccess(same, touchedDuringApply: false), "")
    }

    // MARK: P-14/P-15 (21.12) — сообщения связности снимает здоровье, не apply

    // тексты берём из EventErrors — тех же констант, которыми пишет Supervisor
    // (R-3 ревью 16.12: литералы в двух модулях расходились молча)
    private let coreBlind = EventErrors.coreSeesNoNetwork
    private let tunnelDead = EventErrors.tunnelNotReviving

    func testConnectivityNoticesSurviveSuccessfulApply() {
        // после рестарта туннель может быть ещё мёртв — успех apply не снимает
        for e in [coreBlind, tunnelDead] {
            XCTAssertEqual(StaleError.clearedAfterSuccess(e), e)
            XCTAssertEqual(StaleError.clearedAfterSuccess(e, touchedDuringApply: false), e)
        }
    }

    func testCoreSeesNetworkClearsOnlyCoreNotice() {
        XCTAssertEqual(StaleError.clearedWhenCoreSeesNetwork(coreBlind), "")
        // туннель мог остаться мёртвым при живом direct — его не трогаем
        XCTAssertEqual(StaleError.clearedWhenCoreSeesNetwork(tunnelDead), tunnelDead)
        XCTAssertEqual(StaleError.clearedWhenCoreSeesNetwork("битый conf: «А»"), "битый conf: «А»")
        XCTAssertEqual(StaleError.clearedWhenCoreSeesNetwork(""), "")
    }

    func testTunnelsAliveClearsOnlyTunnelNotice() {
        XCTAssertEqual(StaleError.clearedWhenTunnelsAlive(tunnelDead), "")
        XCTAssertEqual(StaleError.clearedWhenTunnelsAlive(coreBlind), coreBlind)
        XCTAssertEqual(StaleError.clearedWhenTunnelsAlive("конфиг: ядро отвергло"),
                       "конфиг: ядро отвергло")
        XCTAssertEqual(StaleError.clearedWhenTunnelsAlive(""), "")
    }

    func testNoRestartPendingClearsBothNotices() {
        XCTAssertEqual(StaleError.clearedWhenNoRestartPending(coreBlind), "")
        XCTAssertEqual(StaleError.clearedWhenNoRestartPending(tunnelDead), "")
        XCTAssertEqual(StaleError.clearedWhenNoRestartPending("не разрешился эндпоинт: h"),
                       "не разрешился эндпоинт: h")
        XCTAssertEqual(StaleError.clearedWhenNoRestartPending(""), "")
    }
}
