import XCTest
@testable import AWGAppRouterKit

/// P-15 (21.12): диагностика «почему демон не попытался восстановить туннель».
/// Контракт: пока всё живо — молчим; любое отклонение (ядро, машина,
/// эндпоинт, пустой in-use) обязано попасть в строку вердикта, а причины
/// отказа clash API обязаны различаться (503 ≠ «API недоступен»).
final class ProbeDiagnosticsTests: XCTestCase {

    private let alive = ProbeDiagnostics.Outcome.alive(delay: 120)

    func testOutcomeDescribesEveryReason() {
        XCTAssertTrue(ProbeDiagnostics.describe(alive).contains("120"))
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.Outcome.noDelay(body: "x"))
                        .contains("200"))
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.Outcome.rejected(status: 503, body: "An error occurred"))
                        .contains("503"))
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.Outcome.unreachable)
                        .contains("соединение"))
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.Outcome.timeout)
                        .contains("таймаут"))
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.Outcome.gateBlocked)
                        .contains("не наш box"))
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.Outcome.malformed)
                        .contains("мусор"))
    }

    func testOnlyAliveIsAlive() {
        XCTAssertTrue(alive.isAlive)
        for o: ProbeDiagnostics.Outcome in [.noDelay(body: "x"),
                                           .rejected(status: 503, body: "x"),
                                           .unreachable, .timeout, .gateBlocked, .malformed] {
            XCTAssertFalse(o.isAlive)
        }
    }

    func testHostDescribesEveryReason() {
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.HostOutcome.alive(target: "1.1.1.1:443"))
                        .contains("1.1.1.1:443"))
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.HostOutcome.noDefaultRoute)
                        .contains("маршрута"))
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.HostOutcome.interfaceUnknown("en8"))
                        .contains("en8"))
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.HostOutcome.unreachable(targets: ["1.1.1.1:443"]))
                        .contains("не ответила"))
        XCTAssertFalse(ProbeDiagnostics.HostOutcome.noDefaultRoute.isAlive)
    }

    /// P-17: проба, ушедшая в наш же tun, и «измерить не удалось» — не
    /// «машина без сети»: блокировать на них восстановление нельзя
    func testUnmeasuredHostIsNotNetworkDown() {
        let viaTunnel = ProbeDiagnostics.HostOutcome.viaTunnel(interface: "en8",
                                                               local: "10.8.1.13")
        let inconclusive = ProbeDiagnostics.HostOutcome.inconclusive("нет IPv4")
        XCTAssertFalse(viaTunnel.isAlive)
        XCTAssertFalse(viaTunnel.isConclusive)
        XCTAssertFalse(inconclusive.isConclusive)
        XCTAssertTrue(ProbeDiagnostics.describe(viaTunnel).contains("туннель"))
        XCTAssertTrue(ProbeDiagnostics.describe(inconclusive).contains("не измерено"))
        XCTAssertTrue(ProbeDiagnostics.hostReachable(viaTunnel))
        XCTAssertTrue(ProbeDiagnostics.hostReachable(inconclusive))
        XCTAssertTrue(ProbeDiagnostics.hostReachable(nil), "проба не запускалась — не блокируем")
        XCTAssertTrue(ProbeDiagnostics.hostReachable(.alive(target: "1.1.1.1:443")))
        XCTAssertFalse(ProbeDiagnostics.hostReachable(.noDefaultRoute))
        XCTAssertFalse(ProbeDiagnostics.hostReachable(.unreachable(targets: ["1.1.1.1:443"])))
    }

    /// неизмеренный исход обязан попасть в лог — иначе «почему не восстановил»
    /// снова не будет видно
    func testNotQuietWhenHostUnmeasured() {
        XCTAssertFalse(ProbeDiagnostics.isQuiet(
            core: alive, host: .viaTunnel(interface: "en8", local: "10.8.1.13"),
            inUse: .tags(["srv-1"]), endpoints: [(tag: "srv-1", outcome: alive)]))
    }

    func testInUseDescribesEmptyReasons() {
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.InUse.tags(["srv-1"]))
                        .contains("srv-1"))
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.InUse.clashSilent)
                        .contains("clash"))
        XCTAssertTrue(ProbeDiagnostics.describe(ProbeDiagnostics.InUse.nothingSelected(enabledCount: 2))
                        .contains("2"))
    }

    func testQuietWhenEverythingAlive() {
        XCTAssertTrue(ProbeDiagnostics.isQuiet(
            core: alive, host: nil, inUse: .tags(["srv-1"]),
            endpoints: [(tag: "srv-1", outcome: alive)]))
    }

    func testNotQuietWhenEndpointRejected() {
        XCTAssertFalse(ProbeDiagnostics.isQuiet(
            core: alive, host: nil, inUse: .tags(["srv-1"]),
            endpoints: [(tag: "srv-1", outcome: .rejected(status: 503, body: "delay test"))]))
    }

    func testNotQuietWhenCoreBlind() {
        XCTAssertFalse(ProbeDiagnostics.isQuiet(
            core: .unreachable, host: .noDefaultRoute, inUse: .tags(["srv-1"]),
            endpoints: [(tag: "srv-1", outcome: .unreachable)]))
    }

    func testNotQuietWhenHostDown() {
        XCTAssertFalse(ProbeDiagnostics.isQuiet(
            core: alive, host: .noDefaultRoute, inUse: .tags(["srv-1"]),
            endpoints: [(tag: "srv-1", outcome: alive)]))
    }

    func testNotQuietWhenClashSilent() {
        XCTAssertFalse(ProbeDiagnostics.isQuiet(
            core: alive, host: nil, inUse: .clashSilent, endpoints: []))
    }

    /// включённые серверы есть, но селекторы их не выбрали — восстановление
    /// не запустится, и это обязано быть видно
    func testNotQuietWhenNothingSelectedButServersEnabled() {
        XCTAssertFalse(ProbeDiagnostics.isQuiet(
            core: alive, host: nil, inUse: .nothingSelected(enabledCount: 1), endpoints: []))
    }

    /// включать нечего — не авария
    func testQuietWhenNoEnabledServers() {
        XCTAssertTrue(ProbeDiagnostics.isQuiet(
            core: alive, host: nil, inUse: .nothingSelected(enabledCount: 0), endpoints: []))
    }

    func testLineCarriesEveryPart() {
        let line = ProbeDiagnostics.line(
            core: .unreachable,
            host: .noDefaultRoute,
            inUse: .tags(["srv-1"]),
            endpoints: [(tag: "srv-1", outcome: .rejected(status: 503,
                                                             body: "An error occurred in the delay test"))],
            verdict: "машина без сети — P-15 пропущен")
        XCTAssertTrue(line.hasPrefix("P-14/P-15 диагностика:"))
        XCTAssertTrue(line.contains("ядро:"))
        XCTAssertTrue(line.contains("машина:"))
        XCTAssertTrue(line.contains("in-use: srv-1"))
        XCTAssertTrue(line.contains("srv-1="))
        XCTAssertTrue(line.contains("503"))
        XCTAssertTrue(line.contains("delay test"))
        XCTAssertTrue(line.contains("P-15 пропущен"))
    }

    func testLineOmitsHostWhenNotProbed() {
        let line = ProbeDiagnostics.line(core: alive, host: nil, inUse: .tags(["srv-1"]),
                                         endpoints: [(tag: "srv-1", outcome: alive)],
                                         verdict: "всё живо")
        XCTAssertFalse(line.contains("машина:"),
                       "хост-проба не выполнялась — выдумывать её исход нельзя")
    }

    func testClipFlattensAndTruncates() {
        XCTAssertEqual(ProbeDiagnostics.clip("a\nb"), "a b")
        let long = String(repeating: "x", count: 200)
        XCTAssertEqual(ProbeDiagnostics.clip(long).count, 81)
        XCTAssertTrue(ProbeDiagnostics.clip(long).hasSuffix("…"))
    }
}
