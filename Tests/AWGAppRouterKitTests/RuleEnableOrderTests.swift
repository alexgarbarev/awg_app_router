import XCTest
@testable import AWGAppRouterKit

/// LR-25/LR-26 (пользовательское UX-ревью 01.12): у каждой строки «Приложения»
/// и «Списки» есть тумбл «включена» + строки можно менять местами перетаскиванием.
/// Порядок строк = приоритет (живой кейс 01.12: bash→vpn1 выше Terminal→vpn2),
/// поэтому оба действия меняют конфиг ядра и обязаны ловиться structuralHash
/// (полный рестарт — по тому же пути, что «Дерево»).
/// Выключенная строка: ни route-, ни dns-правил — трафик идёт ordinary
/// путём (глобальный выбор/страховки). Селектор и DNS-роль остаёмся эмитить:
/// индексная тагировка app-<i>/list-<i> стабильна, конфиг дельта минимальна.
final class RuleEnableOrderTests: XCTestCase {

    private func conf(host: String) -> String {
        """
        [Interface]
        PrivateKey = rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=
        Address = 10.8.1.4/32
        DNS = 172.29.172.254
        MTU = 1420

        [Peer]
        PublicKey = RPAMt8K1rgm6gV0WM7vlh/sUk8jn953yMf65HZ8LsLw=
        PresharedKey = jLv+g4pVQQ+N04COKlUyCeAttms38cD/XBll4tOFD5s=
        Endpoint = \(host):31101
        PersistentKeepalive = 25
        """
    }

    private func server() throws -> ConfigBuilder.Endpoint {
        .init(id: "srv-1",
              profile: try ConfParser.parse(text: conf(host: "203.0.113.1"), name: "s1"),
              enabled: true)
    }

    private func builder(apps: [AppRule] = [], lists: [AddressRule] = []) throws -> ConfigBuilder {
        ConfigBuilder(servers: [try server()], apps: apps, lists: lists,
                      gateway: "192.168.1.1", globalChoice: "direct",
                      dnsIntercept: true)
    }

    private func build(_ b: ConfigBuilder) throws -> [String: Any] {
        let data = try b.buildJSON().data(using: .utf8)!
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
    private func routeRules(_ b: ConfigBuilder) throws -> [[String: Any]] {
        (((try build(b))["route"] as? [String: Any])?["rules"] as? [[String: Any]]) ?? []
    }
    private func dnsRules(_ b: ConfigBuilder) throws -> [[String: Any]] {
        let dns = (try build(b))["dns"] as? [String: Any]
        return (dns?["rules"] as? [[String: Any]]) ?? []
    }
    private func tags(_ b: ConfigBuilder) throws -> [String] {
        let ubs = ((try build(b))["outbounds"] as? [[String: Any]]) ?? []
        return ubs.compactMap { $0["tag"] as? String }
    }

    // MARK: поле enabled в модели

    func testEnabledDefaultsTrueAndSurvivesRoundTrip() throws {
        var app = AppRule(name: "curl", path: "/usr/bin/curl", isCLI: true)
        XCTAssertTrue(app.enabled, "новая строка включена (старое поведение)")
        app.enabled = false
        let back = try JSONDecoder().decode(AppRule.self,
                                            from: JSONEncoder().encode(app))
        XCTAssertFalse(back.enabled)
        var list = AddressRule(name: "l", domains: ["a.com"])
        XCTAssertTrue(list.enabled)
        list.enabled = false
        let backL = try JSONDecoder().decode(AddressRule.self,
                                             from: JSONEncoder().encode(list))
        XCTAssertFalse(backL.enabled)
    }

    func testOldJSONWithoutEnabledKeyDecodesEnabled() throws {
        // старый state.json / старый GUI→демон JSON: ключа нет → включена
        // (поведение до LR-25 побайтово), тумбл не должен «выключить» мир
        let appJSON = #"{"name":"curl","path":"/usr/bin/curl","isCLI":true}"#
        XCTAssertTrue(try JSONDecoder().decode(AppRule.self,
                            from: Data(appJSON.utf8)).enabled)
        let listJSON = #"{"name":"l","domains":["a.com"]}"#
        XCTAssertTrue(try JSONDecoder().decode(AddressRule.self,
                            from: Data(listJSON.utf8)).enabled)
    }

    // MARK: выключенная строка не даёт правил

    func testDisabledAppEmitsNoRouteAndNoDNSRules() throws {
        let on = AppRule(name: "A", path: "/Applications/A.app/Contents/MacOS/A",
                         bundlePath: "/Applications/A.app")
        var off = AppRule(name: "B", path: "/Applications/B.app/Contents/MacOS/B",
                          bundlePath: "/Applications/B.app")
        off.enabled = false
        let r = try routeRules(builder(apps: [on, off]))
        let d = try dnsRules(builder(apps: [on, off]))
        func hits(_ rules: [[String: Any]], _ sub: String) throws -> Int {
            try rules.filter {
                String(data: try JSONSerialization.data(withJSONObject: $0), encoding: .utf8)!
                    .contains(sub) }.count
        }
        XCTAssertEqual(try hits(r, "A\\\\.app"), 2, "включённое правило на месте (resolve + route, P-12)")
        XCTAssertEqual(try hits(r, "B\\\\.app"), 0, "выключенное приложение не даёт route-правил")
        XCTAssertEqual(try hits(d, "B\\\\.app"), 0, "и dns-правил (зеркало)")
    }

    func testDisabledListEmitsNoRules() throws {
        var off = AddressRule(name: "off", domains: ["banned.example"])
        off.enabled = false
        let on = AddressRule(name: "on", domains: ["ok.example"])
        let r = try routeRules(builder(lists: [off, on]))
        let d = try dnsRules(builder(lists: [off, on]))
        func hits(_ rules: [[String: Any]], _ sub: String) throws -> Int {
            try rules.filter {
                String(data: try JSONSerialization.data(withJSONObject: $0), encoding: .utf8)!
                    .contains(sub) }.count
        }
        XCTAssertEqual(try hits(r, "banned.example"), 0)
        XCTAssertEqual(try hits(r, "ok.example"), 1)
        XCTAssertEqual(try hits(d, "banned.example"), 0)
        XCTAssertEqual(try hits(d, "ok.example"), 1)
    }

    func testDisabledEntityKeepsSelectorTag() throws {
        // тагировка app-<i>/list-<i> привязана к ряду таблицы; выключенная
        // строка оставляет селектор (пустой лишний таг дешевле рассинхрона
        // conns-колонки и hot-DNS плана, чем дыра в нумерации)
        var off = AppRule(name: "B", path: "/bin/b", isCLI: true)
        off.enabled = false
        var lo = AddressRule(name: "lo", domains: ["x.example"])
        lo.enabled = false
        let t = try tags(builder(apps: [off], lists: [lo]))
        XCTAssertTrue(t.contains("app-0"), "селектор выключенного приложения остаётся")
        XCTAssertTrue(t.contains("list-0"), "селектор выключенного списка остаётся")
    }

    // MARK: оба действия — структурные (ловятся structuralHash)

    func testToggleEnabledIsStructural() throws {
        let a = AppRule(name: "A", path: "/bin/a", isCLI: true)
        var off = a
        off.enabled = false
        let h1 = try ConfigBuilder.structuralHash(of: builder(apps: [a]).buildJSON())
        let h2 = try ConfigBuilder.structuralHash(of: builder(apps: [off]).buildJSON())
        XCTAssertNotEqual(h1, h2, "выключение меняет правила → рестарт ядра")
    }

    func testReorderAppsIsStructural() throws {
        // порядок = приоритет (testChainPrecedenceIsRowOrder), значит перестановка
        // обязана быть замечена демоном так же, как смена правил
        let a = AppRule(name: "A", path: "/bin/a", isCLI: true, processTree: true)
        let b = AppRule(name: "B", path: "/bin/b", isCLI: true, processTree: true)
        let h1 = try ConfigBuilder.structuralHash(of: builder(apps: [a, b]).buildJSON())
        let h2 = try ConfigBuilder.structuralHash(of: builder(apps: [b, a]).buildJSON())
        XCTAssertNotEqual(h1, h2, "перестановка строк меняет приоритет → рестарт")
    }
}
