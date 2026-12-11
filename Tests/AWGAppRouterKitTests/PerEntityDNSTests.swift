import XCTest
@testable import AWGAppRouterKit

/// Шаг 1.2.0-③: per-entity dns.rules. Пока dns.rules знает только AI-ключевые
/// слова, приложение за vpn1 резолвит ВСЁ (кроме AI) через общий role-final —
/// при глобальном direct это тихая утечка к провайдеру (хостка 30.11). Модель
/// v2 «route = DNS»: у каждой сущности своё dns-правило на свою роль с ТЕМИ ЖЕ
/// процессными условиями, что и route-правило.
/// ОГРАНИЧЕНИЕ (ревью ③, F-2): матчинг по владельцу UDP-сокета запроса —
/// закрывает утечку для приложений со своим резолвером (Chromium/Electron, Go,
/// dig). getaddrinfo-приложения резолвит общий mDNSResponder: этим правилом его
/// запросы не матчатся, но с P-12 (DNS-перехват, FakeIPDNSTests) они получают
/// fakeip ядра, а домен резолвит route-правило `resolve` той же ролью.
final class PerEntityDNSTests: XCTestCase {

    private func conf(host: String, dns: Bool) -> String {
        """
        [Interface]
        PrivateKey = rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=
        Address = 10.8.1.4/32
        \(dns ? "DNS = 172.29.172.254" : "")
        MTU = 1420

        [Peer]
        PublicKey = RPAMt8K1rgm6gV0WM7vlh/sUk8jn953yMf65HZ8LsLw=
        PresharedKey = jLv+g4pVQQ+N04COKlUyCeAttms38cD/XBll4tOFD5s=
        Endpoint = \(host):31101
        PersistentKeepalive = 25
        """
    }

    private func profile(_ n: Int, host: String = "203.0.113.1", dns: Bool = true) throws
        -> AWGProfile {
        try ConfParser.parse(text: conf(host: host, dns: dns), name: "s\(n)")
    }

    private func dnsPart(_ b: ConfigBuilder) throws -> [String: Any] {
        ((try JSONSerialization.jsonObject(
            with: try b.buildJSON().data(using: .utf8)!) as? [String: Any])?["dns"]
            as? [String: Any]) ?? [:]
    }

    private func rules(_ dns: [String: Any]) -> [[String: Any]] {
        (dns["rules"] as? [[String: Any]]) ?? []
    }

    private func rule(forServer dns: [String: Any], _ server: String) -> [String: Any]? {
        rules(dns).first { ($0["server"] as? String) == server }
    }

    /// GUI-приложение с детьми: dns-правило = process_path_regex бандла
    func testDNSRuleMirrorsRouteRuleConditions() throws {
        let chrome = AppRule(name: "Chrome",
                             path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                             bundlePath: "/Applications/Google Chrome.app")
        let cla = AppRule(name: "cla", path: "/opt/homebrew/bin/cla", isCLI: true)
        let exact = AppRule(name: "solo", path: "/usr/local/bin/solo", includeChildren: false)
        let b = ConfigBuilder(
            servers: [.init(id: "srv-1", profile: try profile(1), enabled: true)],
            apps: [chrome, cla, exact], gateway: "192.168.1.1")
        let dns = try dnsPart(b)
        let routeRules = ((try JSONSerialization.jsonObject(
            with: try b.buildJSON().data(using: .utf8)!) as? [String: Any])?["route"]
            as? [String: Any])?["rules"] as? [[String: Any]] ?? []

        for (i, app) in [chrome, cla, exact].enumerated() {
            let route = routeRules.first { ($0["outbound"] as? String) == "app-\(i)" }
            guard let route else { return XCTFail("нет route-правила app-\(i)") }
            guard let r = rule(forServer: dns, ConfigBuilder.dnsRoleApp(appIndex: i))
            else { return XCTFail("нет dns-правила на \(ConfigBuilder.dnsRoleApp(appIndex: i))") }
            XCTAssertEqual(r["action"] as? String, "route")
            // процессные условия — слово в слово как у route-правила (тот же
            // матчинг, иначе DNS сущности живёт по своим правилам = ложь UI)
            for key in ["process_name", "process_path", "process_path_regex"] {
                XCTAssertEqual(r[key] as? String, route[key] as? String,
                               "app-\(i): dns/route условие \(key) разъехалось")
            }
        }
    }

    /// Порядок: apps-правила ДО AI-ключевых слов (сущность важнее доменной
    /// страховки), AI — до всего остального (final ловит остаток)
    func testAppRulesPrecedeAIRule() throws {
        let b = ConfigBuilder(
            servers: [.init(id: "srv-1", profile: try profile(1), enabled: true)],
            apps: [AppRule(name: "Chrome", path: "/A/Chrome.app/Contents/MacOS/Chrome",
                           bundlePath: "/A/Chrome.app")], gateway: "192.168.1.1",
            dnsIntercept: true)
        let order = rules(try dnsPart(b)).compactMap { $0["server"] as? String }
        XCTAssertEqual(order, ["role-app-0", "role-ai", ConfigBuilder.fakeipTag],
                       "порядок dns.rules: сущности, затем AI-страховка, затем перехват системного резолвера")
    }

    /// Матрица хэшей: пин/перетык/вкл-выкл сервера — тела ролей (hot, ⑥);
    /// состав приложений — структурный (правила компилируются)
    func testAppRepinKeepsStructuralHashSame() throws {
        let eps = [
            ConfigBuilder.Endpoint(id: "srv-1", profile: try profile(1), enabled: true),
            ConfigBuilder.Endpoint(id: "srv-2", profile: try profile(2, host: "203.0.113.2"),
                                   enabled: true),
        ]
        func hash(serverID: String) throws -> String? {
            let b = ConfigBuilder(
                servers: eps,
                apps: [AppRule(name: "Claude", path: "/A/Claude.app/Contents/MacOS/Claude",
                               bundlePath: "/A/Claude.app", serverID: serverID)],
                gateway: "192.168.1.1")
            return ConfigBuilder.structuralHash(of: try b.buildJSON())
        }
        XCTAssertEqual(try hash(serverID: ""), try hash(serverID: "srv-1"),
                       "перетык приложения = hot (dns-правило статично, тело роли hot)")
        // добавление приложения — структура (новое правило + роль + селектор)
        let two = ConfigBuilder.structuralHash(of: try ConfigBuilder(
            servers: eps,
            apps: [AppRule(name: "Claude", path: "/A/Claude.app/Contents/MacOS/Claude",
                           bundlePath: "/A/Claude.app"),
                   AppRule(name: "Chrome", path: "/A/Chrome.app/Contents/MacOS/Chrome",
                           bundlePath: "/A/Chrome.app")],
            gateway: "192.168.1.1").buildJSON())
        XCTAssertNotEqual(try hash(serverID: ""), two)
    }

    /// С ③ dns-правила ССЫЛАЮТСЯ на role-app — перетык приложения меняет тело
    /// role-app-<i>, и hot-план (шаг ⑥) обязан это увидеть: свап роли доезжает
    /// раньше PUT app-селектора, «трафик уехал, DNS остался» невозможно.
    func testAppRepinPlansRoleAppSwap() throws {
        let eps = [
            ConfigBuilder.Endpoint(id: "srv-1", profile: try profile(1), enabled: true),
            ConfigBuilder.Endpoint(id: "srv-2", profile: try profile(2, host: "203.0.113.2"),
                                   enabled: true),
        ]
        func json(serverID: String) throws -> String {
            try ConfigBuilder(servers: eps,
                              apps: [AppRule(name: "Claude", path: "/A/Claude.app/Contents/MacOS/Claude",
                                             bundlePath: "/A/Claude.app", serverID: serverID)],
                              gateway: "192.168.1.1").buildJSON()
        }
        guard case .hot(let toTunnel, _) = ConfigBuilder.roleSwapPlan(appliedJSON: try json(serverID: "srv-1"),
                                                                      newJSON: try json(serverID: "srv-2"))
        else { return XCTFail("перетык приложения должен планиться hot") }
        XCTAssertTrue(toTunnel.contains { $0.tag == ConfigBuilder.dnsRoleApp(appIndex: 0) },
                      "role-app в hot-плане: свап роли перед селектором")
    }

    /// Глобальный direct + пин в сервер → dns-правило приложения резолвит через
    /// ЕГО сервер (закрываем утечку «приложение за туннелем, DNS к провайдеру»)
    func testPinnedAppResolvesViaOwnServerDespiteGlobalDirect() throws {
        let b = ConfigBuilder(
            servers: [
                .init(id: "srv-1", profile: try profile(1), enabled: true),
                .init(id: "srv-2", profile: try profile(2, host: "203.0.113.2", dns: false),
                      enabled: true),
            ],
            apps: [AppRule(name: "Claude", path: "/A/Claude.app/Contents/MacOS/Claude",
                           bundlePath: "/A/Claude.app", serverID: "srv-2")],
            gateway: "192.168.1.1")   // глобально — direct
        let dns = try dnsPart(b)
        let bodies = ((dns["servers"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(dns["final"] as? String, "role-final")
        let final = bodies.first { ($0["tag"] as? String) == "role-final" }
        XCTAssertEqual(final?["server"] as? String, "192.168.1.1",
                       "глобальный final — роутер (это правильно для остальных)")
        XCTAssertNil(final?["detour"])
        let role = bodies.first { ($0["tag"] as? String) == "role-app-0" }
        XCTAssertEqual(role?["server"] as? String, "1.1.1.1")
        XCTAssertEqual(role?["detour"] as? String, "srv-2",
                       "DNS пина — строго через туннель его сервера")
    }

    /// Тюрьма: нет серверов → dns-роль приложения = block-тело, правило на неё
    /// существует и резолвится (висячих ссылок нет, ConfigReferenceTests до кучи)
    func testPrisonAppDNSRoleIsBlock() throws {
        let b = ConfigBuilder(
            servers: [],
            apps: [AppRule(name: "Chrome", path: "/A/Chrome.app/Contents/MacOS/Chrome",
                           bundlePath: "/A/Chrome.app")], gateway: "192.168.1.1")
        let dns = try dnsPart(b)
        XCTAssertNotNil(rule(forServer: dns, "role-app-0"))
        let body = ((dns["servers"] as? [[String: Any]]) ?? []).first {
            ($0["tag"] as? String) == "role-app-0"
        }
        XCTAssertEqual(body?["detour"] as? String, "block")
    }
}
