import XCTest
@testable import AWGAppRouterKit

/// LR-5 (ветка C): «Напрямую» для приложений — симметрия со списками.
/// Приложение с serverID "direct": direct в пуле селектора app-<i>, выбор
/// легитимен и живёт в тюрьме (как белый список — ревью ④ F-2), DNS-роль
/// «route = DNS» = резолвер роутера. «Авто» ("" = первый включённый) был и
/// остаётся — семантика всех существующих строк; попап GUI делает его явным.
final class AppDirectTests: XCTestCase {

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

    private func profile(host: String) throws -> AWGProfile {
        try ConfParser.parse(text: conf(host: host), name: "s")
    }

    private func servers(_ enabled: [Bool] = [true, true]) throws -> [ConfigBuilder.Endpoint] {
        try zip(["srv-1", "srv-2"], enabled).enumerated().map { (i, p) in
            ConfigBuilder.Endpoint(id: p.0, profile: try profile(host: "203.0.113.\(i + 1)"),
                                   enabled: p.1)
        }
    }

    private func builder(apps: [AppRule], servers en: [Bool] = [true, true],
                         global: String = "direct") throws -> ConfigBuilder {
        ConfigBuilder(servers: try servers(en), apps: apps, gateway: "192.168.1.1",
                      globalChoice: global)
    }

    private func root(_ b: ConfigBuilder) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: try b.buildJSON().data(using: .utf8)!)
            as? [String: Any] ?? [:]
    }

    private func selector(_ b: ConfigBuilder, _ tag: String) throws -> [String: Any]? {
        let ubs = ((try root(b))["outbounds"] as? [[String: Any]]) ?? []
        return ubs.first { ($0["tag"] as? String) == tag }
    }

    // MARK: пул и выбор

    func testAppSelectorPoolIncludesDirect() throws {
        let app = AppRule(name: "Claude", path: "/Applications/Claude.app/Contents/MacOS/Claude")
        let sel = try XCTUnwrap(selector(try builder(apps: [app]), "app-0"))
        XCTAssertEqual(sel["outbounds"] as? [String], ["srv-1", "srv-2", "block", "direct"],
                       "пул приложения = серверы + block + direct (симметрия со списки)")
    }

    func testAppDirectSelectionIsDirect() throws {
        let app = AppRule(name: "curl", path: "/usr/bin/curl", isCLI: true,
                          serverID: "direct")
        let b = try builder(apps: [app])
        XCTAssertEqual(b.selection(for: app), "direct")
        let sel = try XCTUnwrap(selector(b, "app-0"))
        XCTAssertEqual(sel["default"] as? String, "direct",
                       "default штампуется desired — direct переживает рестарт ядра")
    }

    func testAppDirectSurvivesPrison() throws {
        // тюрьма (все серверы выключены) при глобальном «в туннель»: явный
        // direct приложения — легальная побега, НЕ block (тот же контракт,
        // что у белых списков, ревью ④ F-2)
        let app = AppRule(name: "curl", path: "/usr/bin/curl", isCLI: true,
                          serverID: "direct")
        let b = try builder(apps: [app], servers: [false, false], global: "srv-1")
        XCTAssertEqual(b.selection(for: app), "direct")
    }

    func testAppDirectDNSRoleIsRouterResolver() throws {
        // «route = DNS»: direct-приложение резолвит у роутера (без detour),
        // как rest-direct роль — иначе трафик напрямую, а DNS в туннель
        let app = AppRule(name: "curl", path: "/usr/bin/curl", isCLI: true,
                          serverID: "direct")
        let servers = (((try root(try builder(apps: [app])))["dns"] as? [String: Any])?["servers"]
                       as? [[String: Any]]) ?? []
        let role = try XCTUnwrap(servers.first { ($0["tag"] as? String) == "role-app-0" })
        XCTAssertEqual(role["server"] as? String, "192.168.1.1")
        XCTAssertNil(role["detour"], "direct-роль без detour (она и есть наружу)")
    }

    func testAppDirectNotAutoConnectBound() throws {
        // «привязка» автоподключения — только конкретные серверы; direct/авто
        // привязкой не считаются (уже так, закрепляем против дрейфа)
        let bound = ConfigBuilder.autoConnectBoundServerIDs(
            apps: [AppRule(name: "c", path: "/usr/bin/c", serverID: "direct")],
            lists: [])
        XCTAssertTrue(bound.isEmpty)
    }

    // MARK: structuralHash обязан видеть состав пула

    func testStructuralHashDetectsSelectorPoolChange() throws {
        // Ядро принимает PUT только на теги из своего пула: если пул селектора
        // изменился (апгрейд демона: direct в app-<i>), hot-путь обязан
        // уступить рестарту. default по-прежнему hot (иначе тумблы дорожают).
        let app = AppRule(name: "Claude", path: "/Applications/Claude.app/Contents/MacOS/Claude")
        let json = try builder(apps: [app]).buildJSON()
        guard var obj = try JSONSerialization.jsonObject(with: json.data(using: .utf8)!)
                as? [String: Any],
              var ubs = obj["outbounds"] as? [[String: Any]] else {
            return XCTFail("конфиг не разбирается")
        }
        let i = ubs.firstIndex { ($0["tag"] as? String) == "app-0" }
        let j = ubs.firstIndex { ($0["tag"] as? String) == "sel-global" }
        guard let si = i, let gj = j else { return XCTFail("селекторов нет") }
        // вырезать direct из app-0 (симулируем ядро со СТАРЫМ пулом) и из
        // sel-global (второй независимый селектор — тоже должен ловиться)
        ubs[si]["outbounds"] = ((ubs[si]["outbounds"] as? [String]) ?? []).filter { $0 != "direct" }
        ubs[gj]["outbounds"] = ((ubs[gj]["outbounds"] as? [String]) ?? []).filter { $0 != "direct" }
        obj["outbounds"] = ubs
        let old = String(data: try JSONSerialization.data(withJSONObject: obj,
                                                          options: [.sortedKeys]),
                         encoding: .utf8)!
        XCTAssertNotEqual(ConfigBuilder.structuralHash(of: json),
                          ConfigBuilder.structuralHash(of: old),
                          "разный состав outbounds селектора = разная структура (PUT old ядро отвергнет)")
    }

    func testStructuralHashStillIgnoresSelectorDefault() throws {
        // hot-тумблы не дорожают: default — не структура
        let b1 = try builder(apps: [AppRule(name: "A", path: "/Applications/A.app/Contents/MacOS/A",
                                            serverID: "srv-1")])
        let b2 = try builder(apps: [AppRule(name: "A", path: "/Applications/A.app/Contents/MacOS/A",
                                            serverID: "srv-2")])
        XCTAssertEqual(ConfigBuilder.structuralHash(of: try b1.buildJSON()),
                       ConfigBuilder.structuralHash(of: try b2.buildJSON()))
    }
}
