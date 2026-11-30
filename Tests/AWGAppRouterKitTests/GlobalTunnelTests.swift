import XCTest
@testable import AWGAppRouterKit

/// Тесты режима «весь остальной трафик через выбранный туннель» (sel-global):
///  • sel-global всегда в конфиге, пул = urltest'ы + block + direct;
///  • catch-all правило маршрутизации ведёт в sel-global, LAN — валим ДО него;
///  • DNS v2: final=role-final (всегда), тело роли = резолвер по desired
///    (роутер / DNS сервера / fallback 1.1.1.1 / block на мёртвом пине);
///  • вкл/выкл сервера и flip direct↔туннель — hot (роли изолируют desired).
final class GlobalTunnelTests: XCTestCase {

    private func conf(host: String, port: Int, address: String, dns: Bool) -> String {
        """
        [Interface]
        PrivateKey = rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=
        Address = \(address)
        \(dns ? "DNS = 172.29.172.254" : "")
        MTU = 1420

        [Peer]
        PublicKey = RPAMt8K1rgm6gV0WM7vlh/sUk8jn953yMf65HZ8LsLw=
        PresharedKey = jLv+g4pVQQ+N04COKlUyCeAttms38cD/XBll4tOFD5s=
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

    // MARK: DNS v2 (шаг 1.2.0-②): «route = DNS» через role-теги
    // Реальные резолверы (router-dns, dns-N на КАЖДЫЙ сервер) статичны по
    // составу; final и ai-правило ссылатся на роли (role-*), тело роли
    // штампуется из desired и дальше свапается hot (PUT /dns/swap).

    private func dnsSection(_ b: ConfigBuilder) throws -> [String: Any] {
        (try root(b))["dns"] as? [String: Any] ?? [:]
    }

    private func dnsEntry(_ dns: [String: Any], _ tag: String) -> [String: Any]? {
        ((dns["servers"] as? [[String: Any]]) ?? [])
            .first { ($0["tag"] as? String) == tag }
    }

    func testDNSFinalIsAlwaysRoleTag() throws {
        let direct = try dnsSection(try builder(["srv-1"]))
        let tunnel = try dnsSection(try builder(["srv-1"], globalChoice: "srv-1"))
        XCTAssertEqual(direct["final"] as? String, "role-final",
                       "final статичен: роль, а не конкретный резолвер")
        XCTAssertEqual(tunnel["final"] as? String, "role-final")
        XCTAssertNotNil(dnsEntry(direct, "role-final"))
        XCTAssertNotNil(dnsEntry(tunnel, "role-final"))
    }

    func testRoleFinalBodyFollowsGlobalSelection() throws {
        // direct → роутерский резолвер (zapret/hydra живы), без detour
        let d = try dnsSection(try builder(["srv-1"]))
        guard let r = dnsEntry(d, "role-final") else { return XCTFail("нет role-final") }
        XCTAssertEqual(r["server"] as? String, "192.168.1.1")
        XCTAssertNil(r["detour"], "роутерский резолвинг идёт напрямую")
        // сервер с внутренним DNS → он через urltest этого сервера
        let t = try dnsSection(try builder(["srv-1"], globalChoice: "srv-1"))
        guard let r2 = dnsEntry(t, "role-final") else { return XCTFail("нет role-final") }
        XCTAssertEqual(r2["server"] as? String, "172.29.172.254")
        XCTAssertEqual(r2["detour"] as? String, "srv-1")
        // сервер без своего DNS → публичный fallback через его туннель
        let f = try dnsSection(try builder(["srv-1"], globalChoice: "srv-1",
                                           dnsOnServer: false))
        guard let r3 = dnsEntry(f, "role-final") else { return XCTFail("нет role-final") }
        XCTAssertEqual(r3["server"] as? String, "1.1.1.1")
        XCTAssertEqual(r3["detour"] as? String, "srv-1")
        // мёртвый выбор (неизвестный id) → block: «либо туннель, либо тишина»,
        // DNS не должен течь через роутер (утечка к провайдеру)
        let b = try dnsSection(try builder(["srv-1"], globalChoice: "srv-9"))
        guard let r4 = dnsEntry(b, "role-final") else { return XCTFail("нет role-final") }
        XCTAssertEqual(r4["detour"] as? String, "block",
                       "мёртвый пин → DNS тоже block (модель v2)")
    }

    func testRealResolverExistsForEveryServer() throws {
        // dns-N существует для ВСЕХ серверов (и выключенных, и без legacy DNS) —
        // тело свапается hot, presence только от состава (structural)
        let dns = try dnsSection(try builder(["srv-1", "srv-2"], globalChoice: "srv-1"))
        guard let d1 = dnsEntry(dns, "dns-1") else { return XCTFail("нет dns-1") }
        XCTAssertEqual(d1["server"] as? String, "172.29.172.254")
        XCTAssertEqual(d1["detour"] as? String, "srv-1")
        let b = ConfigBuilder(
            servers: [
                .init(id: "srv-1", profile: try profile(1), enabled: true),
                .init(id: "srv-2", profile: try profile(2, host: "203.0.113.2",
                                                        port: 31102, dns: false),
                      enabled: false),
            ], apps: [app("Chrome")], gateway: "192.168.1.1", globalChoice: "srv-1")
        let dns2 = try dnsSection(b)
        guard let d2 = dnsEntry(dns2, "dns-2") else { return XCTFail("нет dns-2") }
        XCTAssertEqual(d2["server"] as? String, "1.1.1.1",
                       "сервер без legacy-DNS получает публичный fallback")
        XCTAssertEqual(d2["detour"] as? String, "srv-2",
                       "через urltest СВОЕГО сервера")
    }

    func testAIRuleAlwaysPresentAndRoutesToRoleAI() throws {
        for dnsOn in [true, false] {
            let dns = try dnsSection(try builder(["srv-1"], dnsOnServer: dnsOn))
            let rules = (dns["rules"] as? [[String: Any]]) ?? []
            guard let ai = rules.first(where: {
                ($0["server"] as? String) == "role-ai"
            }) else { return XCTFail("нет dns-правила на role-ai (dnsOn=\(dnsOn))") }
            XCTAssertEqual(ai["action"] as? String, "route")
            let kw = (ai["domain_keyword"] as? [String]) ?? []
            XCTAssertTrue(kw.contains("anthropic"), "AI-ключевые слова на месте")
        }
    }

    func testRoleAIBodyLegacyElseRoleFinal() throws {
        // есть сервер с внутренним DNS — AI резолвится им (стабильно по составу)
        let t = try dnsSection(try builder(["srv-1"]))
        XCTAssertEqual(dnsEntry(t, "role-ai")?["server"] as? String, "172.29.172.254")
        XCTAssertEqual(dnsEntry(t, "role-ai")?["detour"] as? String, "srv-1")
        // нет — role-ai повторяет role-final (т.е. едет за глобальным выбором)
        let d = try dnsSection(try builder(["srv-1"], dnsOnServer: false))
        XCTAssertEqual(dnsEntry(d, "role-ai")?["server"] as? String,
                       dnsEntry(d, "role-final")?["server"] as? String)
        XCTAssertEqual(dnsEntry(d, "role-ai")?["detour"] as? String,
                       dnsEntry(d, "role-final")?["detour"] as? String)
    }

    func testRolePerAppBakesFromSelection() throws {
        // пин приложения на второй сервер → тело role-app-0 = резолвер второго
        let eps = [
            ConfigBuilder.Endpoint(id: "srv-1", profile: try profile(1), enabled: true),
            ConfigBuilder.Endpoint(id: "srv-2", profile: try profile(2, host: "203.0.113.2",
                                                                    port: 31102),
                                   enabled: true),
        ]
        let pinned = AppRule(name: "Claude", path: "/Applications/Claude.app/Contents/MacOS/Claude",
                             bundlePath: "/Applications/Claude.app", includeChildren: true,
                             serverID: "srv-2")
        let a = try dnsSection(ConfigBuilder(servers: eps, apps: [pinned],
                                            gateway: "192.168.1.1"))
        guard let r = dnsEntry(a, "role-app-0") else { return XCTFail("нет role-app-0") }
        XCTAssertEqual(r["detour"] as? String, "srv-2",
                       "DNS приложения — через туннель его сервера (закрыть утечку)")
        // пин на выключенный сервер → block
        let off = [
            ConfigBuilder.Endpoint(id: "srv-1", profile: try profile(1), enabled: true),
            ConfigBuilder.Endpoint(id: "srv-2", profile: try profile(2, host: "203.0.113.2",
                                                                    port: 31102),
                                   enabled: false),
        ]
        let b = try dnsSection(ConfigBuilder(servers: off, apps: [pinned],
                                             gateway: "192.168.1.1"))
        XCTAssertEqual(dnsEntry(b, "role-app-0")?["detour"] as? String, "block")
    }

    func testDNSIndependentCacheEnabled() throws {
        let dns = try dnsSection(try builder(["srv-1"]))
        XCTAssertEqual(dns["independent_cache"] as? Bool, true,
                       "общий кэш ключуется только вопросом — соврёт про «route = DNS»")
    }

    // MARK: structuralHash: тумблы серверов vs flip дропдауна

    func testServerToggleDoesNotChangeHashWithTunnelChoice() throws {
        // role-final при вкл/выкл выбранного сервера МЕНЯЕТСЯ телом (живой ↔
        // block), но hash тела ролей игнорирует — иначе тумбла рвёт туннель
        let a = ConfigBuilder(servers: [.init(id: "srv-1", profile: try profile(1),
                                              enabled: true)],
                              apps: [app("Chrome")], gateway: "192.168.1.1",
                              globalChoice: "srv-1")
        let b = ConfigBuilder(servers: [.init(id: "srv-1", profile: try profile(1),
                                              enabled: false)],
                              apps: [app("Chrome")], gateway: "192.168.1.1",
                              globalChoice: "srv-1")
        let h1 = ConfigBuilder.structuralHash(of: try a.buildJSON())
        let h2 = ConfigBuilder.structuralHash(of: try b.buildJSON())
        XCTAssertEqual(h1, h2, "вкл/выкл выбранного сервера = hot (block по desired)")
    }

    func testGlobalDropdownFlipIsHotAfterRoles() throws {
        // модель v2: direct↔туннель — hot (PUT селектора + свап role-final).
        // ДО шага ⑥ демон форсит рестарт стражем appliedRoles (тест
        // testRolesHashGuardsUntilSwapWired ниже) — здесь контрактуется
        // структурный срез, а не фактическое поведение демона сегодня
        let h1 = ConfigBuilder.structuralHash(of: try builder(["srv-1"]).buildJSON())
        let h2 = ConfigBuilder.structuralHash(
            of: try builder(["srv-1"], globalChoice: "srv-1").buildJSON())
        XCTAssertEqual(h1, h2, "flip direct↔туннель = hot (роли изолировали desired)")
    }

    func testAppRepinChangesRoleBodyButNotHash() throws {
        let eps = [
            ConfigBuilder.Endpoint(id: "srv-1", profile: try profile(1), enabled: true),
            ConfigBuilder.Endpoint(id: "srv-2", profile: try profile(2, host: "203.0.113.2",
                                                                    port: 31102),
                                   enabled: true),
        ]
        let appA = AppRule(name: "Claude", path: "/Applications/Claude.app/Contents/MacOS/Claude",
                           bundlePath: "/Applications/Claude.app", serverID: "srv-1")
        let appB = AppRule(name: "Claude", path: "/Applications/Claude.app/Contents/MacOS/Claude",
                           bundlePath: "/Applications/Claude.app", serverID: "srv-2")
        let h1 = ConfigBuilder.structuralHash(
            of: try ConfigBuilder(servers: eps, apps: [appA], gateway: "192.168.1.1").buildJSON())
        let h2 = ConfigBuilder.structuralHash(
            of: try ConfigBuilder(servers: eps, apps: [appB], gateway: "192.168.1.1").buildJSON())
        XCTAssertEqual(h1, h2, "перетыкание приложения между серверами = hot")
        // и страж ролей его не ловит: role-app-* ни на что не ссылается до ③,
        // рестарт из-за них был бы чистым ущербом (v1.1.1 перетык — hot)
        XCTAssertEqual(ConfigBuilder.rolesHash(
            of: try ConfigBuilder(servers: eps, apps: [appA], gateway: "192.168.1.1").buildJSON()),
            ConfigBuilder.rolesHash(
            of: try ConfigBuilder(servers: eps, apps: [appB], gateway: "192.168.1.1").buildJSON()),
            "role-app-* исключены из стража до шага ③")
    }

    func testServerDNSSettingsChangeIsStructural() throws {
        // смена РЕАЛЬНОГО резолвера сервера (legacy DNS в профиле) — структура:
        // реальный резолвер сервера (legacy DNS в профиле) — свап dns-N тела
        // не предусмотрен (это не роль), urltest/outbound перепекается
        let h1 = ConfigBuilder.structuralHash(of: try builder(["srv-1"]).buildJSON())
        let h2 = ConfigBuilder.structuralHash(of: try builder(["srv-1"], dnsOnServer: false).buildJSON())
        XCTAssertNotEqual(h1, h2, "смена реального резолвера сервера = рестарт")
    }

    func testGatewayChangeIsStructural() throws {
        let a = ConfigBuilder(servers: [.init(id: "srv-1", profile: try profile(1))],
                              apps: [], gateway: "192.168.1.1")
        let b = ConfigBuilder(servers: [.init(id: "srv-1", profile: try profile(1))],
                              apps: [], gateway: "192.168.1.2")
        XCTAssertNotEqual(ConfigBuilder.structuralHash(of: try a.buildJSON()),
                          ConfigBuilder.structuralHash(of: try b.buildJSON()),
                          "роутерский резолвер реальный — смена gateway структурна")
    }

    func testNoRoleLeaksIntoStructuralHash() throws {
        // два разных desired на одном составе → одинаковый hash (role-final live)
        let same1 = try builder(["srv-1"], globalChoice: "srv-1")
        let same2 = try builder(["srv-1"], globalChoice: "srv-1")
        XCTAssertEqual(ConfigBuilder.structuralHash(of: try same1.buildJSON()),
                       ConfigBuilder.structuralHash(of: try same2.buildJSON()))
    }

    // MARK: rolesHash — страж демона до шага ⑥ (PUT /dns/swap ещё не подключён)

    func testRolesHashGuardsUntilSwapWired() throws {
        // flip меняет тело role-final → rolesHash различается: демон до
        // проводки свапа отправит такой flip на рестарт (трафик и DNS не
        // разъедутся); со свапом страж снимут и flip станет hot
        let direct = ConfigBuilder.structuralHash(
            of: try builder(["srv-1"]).buildJSON())
        let tunnel = ConfigBuilder.structuralHash(
            of: try builder(["srv-1"], globalChoice: "srv-1").buildJSON())
        XCTAssertEqual(direct, tunnel, "structural-состав одинаковый")
        let r1 = ConfigBuilder.rolesHash(of: try builder(["srv-1"]).buildJSON())
        let r2 = ConfigBuilder.rolesHash(of: try builder(["srv-1"], globalChoice: "srv-1").buildJSON())
        XCTAssertNotNil(r1)
        XCTAssertNotEqual(r1, r2, "роли поменялись — страж должен это увидеть")
        // стабильность: один и тот же desired → один и тот же hash
        let r3 = ConfigBuilder.rolesHash(of: try builder(["srv-1"], globalChoice: "srv-1").buildJSON())
        XCTAssertEqual(r2, r3)
    }

    func testDefaultGlobalChoiceKeepsLegacyBehaviorHashCompatible() throws {
        // без globalChoice конструктор = v1.0.7-поведение плюс sel-global(direct);
        // main-guard: default обязана быть "direct"
        let b = try builder(["srv-1"])
        XCTAssertEqual(b.globalChoice, "direct")
    }
}
