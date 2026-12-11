import XCTest
@testable import AWGAppRouterKit

/// Готовящиеся контракты фич 1–2 (решение хостки 11.12):
///  • галочка «перехват системного DNS» — XPC v21 + поля снимка;
///  • детектор fake-IP роутера — чистая логика вердикта и DNS-кодек.
final class RouterFakeIPTests: XCTestCase {

    // ---- DaemonState: новые поля ----

    /// старый демон без полей → выключенный перехват, ложной тревоги нет
    func testOldSnapshotDecodesDefaults() throws {
        let old = """
        {"generation":3,"bootID":"b1","mode":"running","boxRunning":true,"tunUp":true,
         "sealed":false,"lastError":"","servers":[],"appRoutes":[],
         "autostartConnect":false,"daemonVersion":"1.5.2","proto":"19",
         "globalChoice":"direct","globalActual":""}
        """
        let s = try JSONDecoder().decode(DaemonState.self, from: Data(old.utf8))
        XCTAssertFalse(s.dnsIntercept)
        XCTAssertFalse(s.routerFakeIP)
        XCTAssertEqual(s.routerFakeIPDetail, "")
    }

    func testRoundTripAndFingerprint() throws {
        let s = DaemonState(dnsIntercept: true, routerFakeIP: true,
                            routerFakeIPDetail: "github.com → 198.18.0.7")
        let back = try JSONDecoder().decode(DaemonState.self,
                                           from: JSONEncoder().encode(s))
        XCTAssertTrue(back.dnsIntercept)
        XCTAssertTrue(back.routerFakeIP)
        XCTAssertEqual(back.routerFakeIPDetail, "github.com → 198.18.0.7")
        XCTAssertNotEqual(DaemonState(dnsIntercept: true).fingerprint,
                          DaemonState(dnsIntercept: false).fingerprint,
                          "флаг виден пользователю — попадает в fingerprint")
        XCTAssertNotEqual(DaemonState(routerFakeIP: true).fingerprint,
                          DaemonState(routerFakeIP: false).fingerprint,
                          "предупреждение обязано перепубликовывать снимок")
        // V21-02 (ревью 11.12): смена ОДНОЙ детали вердикта — видимое событие
        // (тултип ворнинга), fingerprint обязан его пропустить наружу
        XCTAssertNotEqual(
            DaemonState(routerFakeIP: true, routerFakeIPDetail: "github.com: 198.18.0.7").fingerprint,
            DaemonState(routerFakeIP: true, routerFakeIPDetail: "cloudflare.com: 198.19.0.4").fingerprint,
            "detail не в fingerprint — publishIfChanged глотает обновление тултипа")
    }

    // ---- селектор XPC v21 ----

    func testV21SelectorAndVersion() {
        XCTAssertEqual(appRouterProtocolVersion, "21")
        let d = protocol_getMethodDescription(AWGAppRouterDaemon.self,
                                              Selector("setDNSIntercept:reply:"),
                                              true, true)
        XCTAssertNotNil(d.name, "протокол обязан объявить селектор галочки (v21)")
    }

    // ---- ConfigBuilder: диапазон-детектор ----

    func testInRouterFakeRange() {
        XCTAssertTrue(ConfigBuilder.isRouterFakeIP("198.18.0.7"))
        XCTAssertTrue(ConfigBuilder.isRouterFakeIP("198.19.255.254"))   // /15: обе половины
        XCTAssertFalse(ConfigBuilder.isRouterFakeIP("198.17.255.255"))
        XCTAssertFalse(ConfigBuilder.isRouterFakeIP("198.20.0.6"))
        XCTAssertFalse(ConfigBuilder.isRouterFakeIP("140.82.112.4"))
        XCTAssertFalse(ConfigBuilder.isRouterFakeIP("hostname"))
        XCTAssertFalse(ConfigBuilder.isRouterFakeIP(""))
    }

    // ---- вердикт детектора ----

    private let realGitHub = ["140.82.112.4"]

    func testHonestWhenSystemNotInRange() {
        // честный роутер: тот же ответ, что «честный путь»
        XCTAssertEqual(RouterFakeIPCheck.verdict(system: realGitHub, honest: realGitHub),
                       .honest)
        // GeoDNS-расхождение (ответы разные, но системный не из fake-диапазона) —
        // НЕ ложимся: сигнал обязан быть именно fake-адресом
        XCTAssertEqual(RouterFakeIPCheck.verdict(system: ["93.184.216.34"], honest: realGitHub),
                       .honest)
    }

    func testNoDataWhenSystemEmpty() {
        XCTAssertEqual(RouterFakeIPCheck.verdict(system: [], honest: realGitHub), .noData)
        // только IPv6-ответы (v4 нет) — данных для вердикта нет
        XCTAssertEqual(RouterFakeIPCheck.verdict(system: ["::1"], honest: realGitHub), .noData)
    }

    func testLyingWhenSystemInRange() {
        XCTAssertEqual(RouterFakeIPCheck.verdict(system: ["198.18.0.7"], honest: realGitHub),
                       .lying(system: ["198.18.0.7"], real: realGitHub))
        // честный путь не ответил — адрес из RFC2544 для публичного домена сам
        // по себе доказательство: всё равно «лгут», просто без подтверждения
        XCTAssertEqual(RouterFakeIPCheck.verdict(system: ["198.18.0.7"], honest: nil),
                       .lying(system: ["198.18.0.7"], real: []))
        // смешанный ответ: в диапазон смотрим по всем, в вердикт кладём fake-часть
        XCTAssertEqual(RouterFakeIPCheck.verdict(system: ["140.82.112.4", "198.19.0.1"],
                                                 honest: realGitHub),
                       .lying(system: ["198.19.0.1"], real: realGitHub))
        // «честный» путь тоже показал адрес из диапазона (прозрачный прокси) —
        // real остаётся пустым: показываем только fake
        XCTAssertEqual(RouterFakeIPCheck.verdict(system: ["198.18.0.7"], honest: ["198.18.0.7"]),
                       .lying(system: ["198.18.0.7"], real: []))
    }

    // ---- DNS-кодек (UDP-зонд честного резолвера) ----

    func testQueryBytes() {
        let q = SimpleDNS.query(id: 0x1234, name: "github.com")
        XCTAssertEqual(Array(q[0..<2]), [0x12, 0x34], "ID")
        XCTAssertEqual(q[2], 0x01); XCTAssertEqual(q[3], 0x00, "RD=1, остальное нули")
        XCTAssertEqual(q[4...5].map(Int.init), [0, 1], "QDCOUNT=1")
        // имя в wire-формате + QTYPE=A + QCLASS=IN
        let name: [UInt8] = [6] + Array("github".utf8) + [3] + Array("com".utf8) + [0]
        XCTAssertEqual(Array(q[12..<(12 + name.count)]), name)
        XCTAssertEqual(Array(q[(12 + name.count)...]), [0, 1, 0, 1])
    }

    func testQueryRejectsJunkNames() {
        XCTAssertTrue(SimpleDNS.query(id: 1, name: "").isEmpty)
        XCTAssertTrue(SimpleDNS.query(id: 1, name: String(repeating: "a", count: 64)).isEmpty,
                      "метка >63 — не строим вовсе")
        XCTAssertTrue(SimpleDNS.query(id: 1, name: "a..b").isEmpty, "пустая метка")
        // V21-07 (ревью 11.12): метку считаем по Character, а в_wire_ идёт
        // UTF-8 — не-ASCII буквы (isLetter true для кириллицы) родили бы
        // packet с length-байтом меньше тела
        XCTAssertTrue(SimpleDNS.query(id: 1, name: "мск.example").isEmpty,
                      "не-ASCII имя — не строим вовсе")
    }

    func testParseRejectsForeignTransactionID() {
        var m = SimpleDNS.query(id: 0x1234, name: "github.com")
        m[2] |= 0x80
        m[6] = 0; m[7] = 1
        m += [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 198, 18, 0, 7]
        XCTAssertEqual(SimpleDNS.parseARecords(m, expectedID: 0x1234), ["198.18.0.7"])
        // V21-08 (ревью 11.12): чужой TXID — пакет не наш (спуфинг/опоздание)
        XCTAssertEqual(SimpleDNS.parseARecords(m, expectedID: 0x9999), [],
                       "TXID не сверялся — вердикт мог строиться на чужом ответе")
    }

    func testParseASkipsCNameAndBadData() {
        // корректный ответ: A 140.82.112.4 и A 140.82.112.5, между ними CNAME
        var m = SimpleDNS.query(id: 0x1234, name: "github.com")
        m[2] |= 0x80   // QR=1 (это ответ; RD-бит 0x0100 уже стоит)
        m[6] = 0; m[7] = 3
        m += [0xC0, 0x0C, 0, 5, 0, 1, 0, 0, 0, 60, 0, 6, 2, 104, 1, 105, 0, 0] // CNAME
        m += [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 140, 82, 112, 4]      // A
        m += [0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 140, 82, 112, 5]      // A
        XCTAssertEqual(SimpleDNS.parseARecords(m), ["140.82.112.4", "140.82.112.5"])
        // мусор/обрезок — пусто, не падает
        XCTAssertTrue(SimpleDNS.parseARecords([1, 2, 3]).isEmpty)
        XCTAssertTrue(SimpleDNS.parseARecords([]).isEmpty)
        var truncated = m
        truncated.removeLast(2)
        XCTAssertEqual(SimpleDNS.parseARecords(truncated), ["140.82.112.4"],
                       "обрезанный хвост обязан не отменять уже разобранные записи")
        // RCODE≠0 → пусто
        var nx = m
        nx[2] |= 0x80
        nx[3] = 0x03   // rcode=3
        XCTAssertTrue(SimpleDNS.parseARecords(nx).isEmpty)
    }
}
