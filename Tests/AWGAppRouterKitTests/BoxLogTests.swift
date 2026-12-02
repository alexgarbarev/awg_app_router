import XCTest
@testable import AWGAppRouterKit

/// LR-40 (запрос пользователя 02.12 + G-4 ревью): конфигурация ядра писала
/// «log.level: debug» — sing-box на debug печатает КАЖДОЕ соединение со
/// sniffed-доменом и пути процессов в /var/log/awgapprouter-box.log
/// (неограниченный append): 400 КиБ за минуты живого теста, износ SSD, CPU
/// на regex-окрашивание и приватный мусор на диске пользователя. По умолчанию
/// теперь warning (ошибки ядра видны, поштучный трафик — нет); debug
/// включается флагом boxLogDebug (демон читает /etc/awgapprouter/diagnostics)
/// — оратель LR-29 (handshake/udp-bind строки) остаётся включаемым.
final class BoxLogTests: XCTestCase {

    private func logLevel(boxLogDebug: Bool) throws -> String {
        let b = ConfigBuilder(servers: [], apps: [],
                              lists: [AddressRule(name: "L", domains: ["a.com"],
                                                  serverID: "direct")],
                              gateway: "192.168.1.1",
                              boxLogDebug: boxLogDebug)
        let data = try XCTUnwrap(b.buildJSON().data(using: .utf8))
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let log = try XCTUnwrap(obj?["log"] as? [String: Any], "секция log обязана быть")
        return try XCTUnwrap(log["level"] as? String)
    }

    func testQuietWarningByDefault() throws {
        XCTAssertEqual(try logLevel(boxLogDebug: false), "warning",
                       "по умолчанию ядро не считает каждое соединение")
    }

    func testDebugUnderDiagnosticsFlag() throws {
        XCTAssertEqual(try logLevel(boxLogDebug: true), "debug",
                       "с флагом диагностики — прежний подробный оратель")
    }
}
