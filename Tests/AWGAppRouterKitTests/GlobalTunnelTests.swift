import XCTest
@testable import AWGAppRouterKit

/// Тесты режима «весь остальной трафик через выбранный туннель» (sel-global):
///  • sel-global всегда в конфиге, пул = urltest'ы + block + direct;
///  • catch-all правило маршрутизации ведёт в sel-global, LAN — валим ДО него;
///  • dns.final: direct → роутер (zapret/hydra живы), туннель → DNS сервера
///    (внутренний DNS) или fallback 1.1.1.1 через urltest этого сервера;
///  • вкл/выкл сервера — hot (hash не меняется), flip дропдауна — структурный.
final class GlobalTunnelTests: XCTestCase {

    private func conf(host: String, port: Int, address: String, dns: Bool) -> String {
        """
        [Interface]
        PrivateKey = aAAbBBcCCdDDeE FFgGhHkK3nNoPqR8sStTuUvV32wX4yz0ABcDefGhIkLm=
        Address = \(address)
        \(dns ? "DNS = 172.29.172.254" : "")
        MTU = 1420

        [Peer]
        PublicKey = qK1GkK8sGdJdJ9nN0mMlLkKjJiIhHgGfFeEdDcCbBaA==
        PresharedKey = yKKsS7dDfFgGhHjJkKlLmMnNoOpPqQrRsStTuUvVwWxXyYzZ0123456789AB=
        Endpoint = \(host):\(port)
        PersistentKeepalive = 25
        """
    }

    private func profile(_ n: Int, host: String = "203.0.113.1", port: Int = 31101,
                         dns: Bool = true) throws -> AWGProfile {
        try ConfParser.parse(text: conf(host: host, port: port,
                                        address: "10.8.1.\(n)/32", dns: dns),
                             name: "srv\(n)")
    }

    private func app(_ name: String) -> AppRule {
        AppRule(name: name, path: "/Applications/\(name).app/Contents/MacOS/\(name)",
                bundlePath: "/Applications/\(name).app", includeChildren: true)
    }

    private func builder(_ ids: [String], globalChoice: String = "direct",
                         dnsOnServer: Bool = true) throws -> ConfigBuilder {
        let eps: [ConfigBuilder.Endpoint] = try ids.enumerated().map { i, id in
            .init(id: id, profile: try profile(i + 1, host: "203.0.113.\(i + 1)",
                                               port: 31101 + i, dns: dnsOnServer))
        }
        return ConfigBuilder(servers: eps, apps: [app("Chrome")],
                             gateway: "192.168.1.1", globalChoice: globalChoice)
    }

    private func root(_ b: ConfigBuilder) throws -> [String: Any] {
        guard let data = try b.buildJSON().data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { XCTFail("конфиг не парсится"); return [:] }
        return obj
    }

    private func selectors(_ root: [String: Any]) -> [String: [String: Any]] {
        let ubs = (root["outbounds"] as? [[String: Any]]) ?? []
        var out: [String: [String: Any]] = [:]
        for u in ubs where (u["type"] as? String) == "selector" {
            if let t = u["tag"] as? String { out[t] = u }
        }
        return out
    }

    private func routeRules(_ root: [String: Any]) -> [[String: Any]] {
        ((root["route"] as? [String: Any])?["rules"] as? [[String: Any]]) ?? []
    }

    // MARK: sel-global существует и его пул

    func testGlobalSelectorAlwaysPresentWithDirectBlockAndUrltests() throws {
        let b = try builder(["srv-1", "srv-2"])
        let sel = selectors(try root(b))[ConfigBuilder.globalSelector]
        XCTAssertNotNil(sel, "sel-global обязан быть в конфиге всегда")
        let members = (sel?["outbounds"] as? [String]) ?? []
        XCTAssertEqual(Set(members), Set(["srv-1", "srv-2", "block", "direct"]),
                       "пул глобального: все urltest + block + direct")
        XCTAssertEqual(sel?["default"] as? String, "direct",
                       "без явного выбора — прямое поведение как раньше")
    }

    // MARK: маршрутизация: LAN-обход и catch-all

    func testCatchAllRoutesToGlobalSelectorAfterEverything() throws {
        let b = try builder(["srv-1"])
        let rules = routeRules(try root(b))
        guard let last = rules.last else { return XCTFail("нет route-правил") }
        XCTAssertEqual(last["outbound"] as? String, ConfigBuilder.globalSelector,
                       "последнее правило — catch-all в sel-global")
        XCTAssertNil(last["process_path"], "catch-all не должен иметь матчеров")
    }

    func testLANBypassRoutesDirectBeforeCatchAll() throws {
        let b = try builder(["srv-1"], globalChoice: "srv-1")
        let rules = routeRules(try root(b))
        let bypasses = rules.filter {
            ($0["outbound"] as? String) == "direct" && ($0["ip_cidr"] != nil)
        }
        XCTAssertFalse(bypasses.isEmpty, "LAN-bypass правила обязательны")
        let merged = bypasses.flatMap { ($0["ip_cidr"] as? [String]) ?? [] }
        for cidr in ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
                     "100.64.0.0/10", "169.254.0.0/16", "fe80::/10"] {
            XCTAssertTrue(merged.contains(cidr), "нет LAN-bypass для \(cidr)")
        }
        // порядок: первый bypass раньше catch-all
        guard let firstBypass = rules.firstIndex(where: {
            ($0["outbound"] as? String) == "direct" && ($0["ip_cidr"] != nil)
        }) else { return }
        let catchAll = rules.count - 1
        XCTAssertLessThan(firstBypass, catchAll, "LAN-bypass должен идти ДО catch-all")
    }

    // MARK: desired-выбор

    func testGlobalSelectionDirectEnabledDisabledUnknown() throws {
        XCTAssertEqual(try builder(["srv-1"]).globalSelection(), "direct")
        XCTAssertEqual(try builder(["srv-1"], globalChoice: "srv-1").globalSelection(),
                       "srv-1", "включённый выбранный сервер")
        // выключенный: снимаете enabled уEndpoint-а — отдельный конструктор
        let off = ConfigBuilder(
            servers: [.init(id: "srv-1", profile: try profile(1), enabled: false)],
            apps: [app("Chrome")], gateway: "192.168.1.1", globalChoice: "srv-1")
        XCTAssertEqual(off.globalSelection(), "block",
                       "выключенный выбранный сервер → block (молчит WAN, решение хостки)")
        let gone = try builder(["srv-1"], globalChoice: "srv-9")
        XCTAssertEqual(gone.globalSelection(), "block", "несуществующий id → block")
    }

    // MARK: DNS

    func testDNSFinalRouterWhenDirect() throws {
        let dns = (try root(try builder(["srv-1"]))["dns"] as? [String: Any])?["final"]
        XCTAssertEqual(dns as? String, "router-dns",
                       "direct → DNS роутера (zapret/hydra работают)")
    }

    func testDNSFinalServerDNSWhenTunnelSelected() throws {
        let obj = try root(try builder(["srv-1", "srv-2"], globalChoice: "srv-2"))
        let dns = obj["dns"] as? [String: Any]
        XCTAssertEqual(dns?["final"] as? String, "dns-2",
                       "внутренний DNS выбранного сервера — критично для юзера")
        let servers = (dns?["servers"] as? [[String: Any]]) ?? []
        XCTAssertTrue(servers.contains { ($0["tag"] as? String) == "dns-2" },
                      "dns-server выбранного сервера обязан существовать")
    }

    func testDNSFallbackResolverWhenServerHasNoDNS() throws {
        let obj = try root(try builder(["srv-1"], globalChoice: "srv-1",
                                       dnsOnServer: false))
        let dns = obj["dns"] as? [String: Any]
        XCTAssertEqual(dns?["final"] as? String, "tun-dns")
        let servers = (dns?["servers"] as? [[String: Any]]) ?? []
        guard let fb = servers.first(where: { ($0["tag"] as? String) == "tun-dns" })
        else { return XCTFail("нет fallback-резолвера tun-dns") }
        XCTAssertEqual(fb["server"] as? String, "1.1.1.1")
        XCTAssertEqual(fb["detour"] as? String, "srv-1",
                       "fallback идёт через urltest выбранного сервера")
    }

    func testDNSStaysRouterWhenChoiceUnknown() throws {
        let obj = try root(try builder(["srv-1"], globalChoice: "srv-9"))
        let dns = (obj["dns"] as? [String: Any])?["final"] as? String
        XCTAssertEqual(dns, "router-dns", "мёртвый выбор → block, но DNS не висячий")
    }

    // MARK: structuralHash: тумблы серверов vs flip дропдауна

    func testServerToggleDoesNotChangeHashWithTunnelChoice() throws {
        // dns.final привязан к ВЫБОРУ (не enabled) → конфиг идентичен по составу,
        // default sel-global меняется, но selector-default игнорируется hash'ем
        let a = ConfigBuilder(servers: [.init(id: "srv-1", profile: try profile(1),
                                              enabled: true)],
                              apps: [app("Chrome")], gateway: "192.168.1.1",
                              globalChoice: "srv-1")
        let b = ConfigBuilder(servers: [.init(id: "srv-1", profile: try profile(1),
                                              enabled: false)],
                              apps: [app("Chrome")], gateway: "192.168.1.1",
                              globalChoice: "srv-1")
        let h1 = try ConfigBuilder.structuralHash(of: a.buildJSON())
        let h2 = try ConfigBuilder.structuralHash(of: b.buildJSON())
        XCTAssertEqual(h1, h2, "вкл/выкл выбранного сервера = hot (block по desired)")
    }

    func testGlobalDropdownFlipIsStructural() throws {
        // dns.final разный → рестарт ядра; это осознанная цена «DNS в туннель»
        let h1 = try ConfigBuilder.structuralHash(of: try builder(["srv-1"]).buildJSON())
        let h2 = try ConfigBuilder.structuralHash(
            of: try builder(["srv-1"], globalChoice: "srv-1").buildJSON())
        XCTAssertNotEqual(h1, h2, "flip direct↔туннель = структурный (DNS-секция)")
    }

    func testDefaultGlobalChoiceKeepsLegacyBehaviorHashCompatible() throws {
        // без globalChoice конструктор = v1.0.7-поведение плюс sel-global(direct);
        // main-guard: default обязана быть "direct"
        let b = try builder(["srv-1"])
        XCTAssertEqual(b.globalChoice, "direct")
    }
}
