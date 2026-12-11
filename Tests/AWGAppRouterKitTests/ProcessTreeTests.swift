import XCTest
@testable import AWGAppRouterKit

/// Шаг 1.2.0-⑨ (Swift-половина): тумбл «включая дерево процессов».
/// GUI-сущность с processTree=true отдаёт ВТОРОЕ правило (route и dns) с
/// движковым условием process_chain_regex (патч awg-process-chain): матчит,
/// если ЛЮБОЙ путь цепочки self+предков совпадает. Это закрывает дыру
/// «Claude.app породил bash→curl, curl ушёл с реальным IP». CLI цепляется по
/// basename (LR-6, ветка D): цепочка — пути (proc_pidpath), а CLI-правило —
/// имя, поэтому chain-условие для CLI = per-element regex «(^|/)<имя>$».
final class ProcessTreeTests: XCTestCase {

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

    private func builder(apps: [AppRule]) throws -> ConfigBuilder {
        ConfigBuilder(
            servers: [.init(id: "srv-1",
                            profile: try ConfParser.parse(text: conf(host: "203.0.113.1"),
                                                          name: "s1"),
                            enabled: true)],
            apps: apps, lists: [], gateway: "192.168.1.1", globalChoice: "direct",
            dnsIntercept: true)
    }

    private struct Rules {
        var route: [[String: Any]]
        var dns: [[String: Any]]
    }

    private func rules(_ b: ConfigBuilder) throws -> Rules {
        let data = try b.buildJSON().data(using: .utf8)!
        let root = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        return Rules(
            route: (root["route"] as? [String: Any])?["rules"] as? [[String: Any]] ?? [],
            dns: ((root["dns"] as? [String: Any])?["rules"] as? [[String: Any]]) ?? [])
    }

    private func firstIndex(_ rules: [[String: Any]], _ key: String) -> Int? {
        rules.firstIndex { $0[key] != nil }
    }

    // MARK: GUI-сущность с деревом

    func testBundleAppWithTreeEmitsChainRuleRightAfterBase() throws {
        let app = AppRule(name: "Claude",
                          path: "/Applications/Claude.app/Contents/MacOS/Claude",
                          bundlePath: "/Applications/Claude.app",
                          processTree: true)
        let r = try rules(builder(apps: [app]))
        // P-12: у приложения теперь ДВА зеркала — resolve (перед route) и route;
        // в каждом chain-правило стоит сразу за базой
        let resolveBase = try XCTUnwrap(r.route.firstIndex {
            ($0["action"] as? String) == "resolve" && $0["process_path_regex"] != nil
        })
        let resolveNext = r.route[resolveBase + 1]
        XCTAssertEqual(resolveNext["action"] as? String, "resolve")
        XCTAssertEqual(resolveNext["server"] as? String,
                       r.route[resolveBase]["server"] as? String,
                       "цепочка резолвится ТОЙ ЖЕ ролью, что база")
        XCTAssertNotNil(resolveNext["process_chain_regex"])
        let base = try XCTUnwrap(r.route.firstIndex {
            ($0["action"] as? String) == "route" && $0["process_path_regex"] != nil
        })
        let next = r.route[base + 1]
        XCTAssertEqual(resolveNext["process_chain_regex"] as? [String],
                       next["process_chain_regex"] as? [String],
                       "resolve и route — одно и то же условие цепочки")
        XCTAssertEqual(next["process_chain_regex"] as? [String],
                       ["^/Applications/Claude\\.app/.*"])
        XCTAssertEqual(next["outbound"] as? String,
                       r.route[base]["outbound"] as? String,
                       "цепочка едет на ТОТ ЖЕ селектор, что база")
        XCTAssertEqual(next["action"] as? String, "route")
        // зеркало в dns: тот же condition, та же роль
        let dbase = try XCTUnwrap(firstIndex(r.dns, "process_path_regex"))
        let dnext = r.dns[dbase + 1]
        XCTAssertEqual(dnext["process_chain_regex"] as? [String],
                       ["^/Applications/Claude\\.app/.*"])
        XCTAssertEqual(dnext["server"] as? String, r.dns[dbase]["server"] as? String)
    }

    func testBinaryOnlyAppTreeChainsExactPath() throws {
        // нет бандла (бинарь вне .app) — база process_path, цепочка — точный
        // путь этим же бинарём (per-element regex не умеет «==», якорим)
        let app = AppRule(name: "tool", path: "/opt/tool/bin/tool",
                          bundlePath: nil, includeChildren: false,
                          processTree: true)
        let r = try rules(builder(apps: [app]))
        // P-12: resolve-пара идёт первой, route-пара — следом; цепочка в обеих
        for action in ["resolve", "route"] {
            let base = try XCTUnwrap(r.route.firstIndex {
                ($0["action"] as? String) == action && $0["process_path"] != nil
            })
            XCTAssertEqual(r.route[base + 1]["process_chain_regex"] as? [String],
                           ["^/opt/tool/bin/tool$"], "action=\(action)")
        }
    }

    // MARK: выключено / CLI

    func testTreeOffEmitsNoChainAnywhere() throws {
        // старый state.json и CLI-созданные сущности: ключа нет → false →
        // поведение байт-в-байт как до шага ⑨
        let app = AppRule(name: "Claude",
                          path: "/Applications/Claude.app/Contents/MacOS/Claude",
                          bundlePath: "/Applications/Claude.app")
        let r = try rules(builder(apps: [app]))
        XCTAssertTrue((r.route + r.dns).allSatisfy { $0["process_chain_regex"] == nil })
    }

    // MARK: LR-6 (ветка D): CLI тоже цепляется, но по basename

    /// CLI-правило матчит process_name (совпал basename), а цепочка ядра —
    /// это proc_pidpath (пути). Значит для chain нужен per-element regex по
    /// basename: «(^|/)<имя>$» совпадёт с элементом /usr/bin/curl и не
    /// совпадёт с /usr/bin/mycurl. Ядро патчить не надо (it matches any
    /// element by regex already).
    func testCLITreeChainsByBasename() throws {
        let cli = AppRule(name: "curl", path: "/usr/bin/curl", bundlePath: nil,
                          includeChildren: false, isCLI: true, processTree: true)
        let r = try rules(builder(apps: [cli]))
        let chains = (r.route + r.dns).compactMap { $0["process_chain_regex"] as? [String] }
        XCTAssertEqual(chains.count, 3, "chain-правило в resolve, в route и зеркало в dns (P-12)")
        XCTAssertTrue(chains.allSatisfy { $0 == ["(^|/)curl$"] },
                      "per-element basename regex, got \(chains)")
        XCTAssertTrue((r.route + r.dns).contains { ($0["process_name"] as? String) == "curl" },
                      "базовое process_name-правило остаётся")
    }

    func testCLITreeOffNeverChains() throws {
        let cli = AppRule(name: "curl", path: "/usr/bin/curl", bundlePath: nil,
                          includeChildren: false, isCLI: true, processTree: false)
        let r = try rules(builder(apps: [cli]))
        XCTAssertTrue((r.route + r.dns).allSatisfy { $0["process_chain_regex"] == nil },
                      "тумбл выключен — конфиг обязан быть побайтово как до LR-6")
    }

    /// Живой кейс 01.12: Terminal.app→vpn2, bash→vpn1, curl из bash пошёл в
    /// vpn1. Механизм — НЕ «ближайший предок» (ядро матчит ЛЮБОЙ элемент
    /// цепочки), а порядок правил: sing-box берёт первое совпавшее, а мы
    /// штампуем правила в порядке строк таблицы. Значит при перестановке
    /// строк победил бы Terminal. Семантику фиксируем тестом.
    func testChainPrecedenceIsRowOrder() throws {
        let bash = AppRule(name: "bash", path: "/bin/bash", bundlePath: nil,
                           includeChildren: false, isCLI: true, processTree: true)
        let term = AppRule(name: "Terminal", path: "/Applications/Terminal.app/Contents/MacOS/Terminal",
                           bundlePath: "/Applications/Terminal.app", processTree: true)
        let data = try builder(apps: [bash, term]).buildJSON().data(using: .utf8)!
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let rules = ((root["route"] as? [String: Any])?["rules"] as? [[String: Any]]) ?? []
        func chainIndex(_ regex: String) -> Int? {
            rules.firstIndex { (($0["process_chain_regex"] as? [String]) ?? []).contains(regex) }
        }
        let bashAt = try XCTUnwrap(chainIndex("(^|/)bash$"), "цепочки bash нет в rules")
        let termAt = try XCTUnwrap(chainIndex("^/Applications/Terminal\\.app/.*"),
                                   "цепочки Terminal нет в rules")
        XCTAssertLessThan(bashAt, termAt,
            "цепочки обеих строк матчают curl — первым обязан идти верхний ряд таблицы")
    }

    func testCLIChainRegexEscapesName() throws {
        // «имя» приходит из имени бинаря и может содержать метасимволы
        let cli = AppRule(name: "my.tool+2", path: "/usr/local/bin/my.tool+2",
                          bundlePath: nil, includeChildren: false, isCLI: true,
                          processTree: true)
        let rules = cli.routeRules(outbound: "srv-1")
        let chain = try XCTUnwrap(rules.last?["process_chain_regex"] as? [String])
        XCTAssertEqual(chain, ["(^|/)my\\.tool\\+2$"])
    }

    // MARK: миграция Codable

    func testDecodingOldStateMeansTreeOff() throws {
        let old = #"[{"name":"a","path":"/a","includeChildren":true,"serverID":"srv-1"}]"#
        let apps = try JSONDecoder().decode([AppRule].self, from: Data(old.utf8))
        XCTAssertEqual(apps.first?.processTree, false)
    }

    func testTreeRoundTripsThroughJSON() throws {
        let app = AppRule(name: "a", path: "/a", processTree: true)
        let data = try JSONEncoder().encode([app])
        let text = String(data: data, encoding: .utf8)!
        XCTAssertTrue(text.contains("\"processTree\":true"))
        XCTAssertEqual(try JSONDecoder().decode([AppRule].self, from: data), [app])
    }

    // MARK: коммутация: тумбл дерева — структурный путь, не hot

    func testTreeToggleIsStructuralNotHot() throws {
        let off = try builder(apps: [AppRule(name: "a",
                                             path: "/Applications/A.app/Contents/MacOS/A",
                                             bundlePath: "/Applications/A.app")]).buildJSON()
        let on = try builder(apps: [AppRule(name: "a",
                                            path: "/Applications/A.app/Contents/MacOS/A",
                                            bundlePath: "/Applications/A.app",
                                            processTree: true)]).buildJSON()
        XCTAssertNotEqual(ConfigBuilder.structuralHash(of: off),
                          ConfigBuilder.structuralHash(of: on),
                          "правила движка меняются — без рестарта ядра не прокатить")
        XCTAssertEqual(ConfigBuilder.roleSwapPlan(appliedJSON: off, newJSON: on), .unchanged,
                       "роли не двинуты: рестарт структурный, свапать нечего")
    }
}
