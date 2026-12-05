import XCTest
@testable import AWGAppRouterKit

/// Шаг 1.2.0-④: списки-сущности (AddressRule). Строка «список» = домены и/или
/// CIDR, едущие на выбранный маршрут (сервер или Direct). Порядок приоритета
/// (план v2): LAN → приложения/CLI → списки → AI-страховка → else.
/// Дедуп с else СОЗНАТЕЛЬНО не делаем: globalChoice меняется hot (PUT
/// sel-global без пересборки конфига), и выброшенное «совпавшее» правило
/// молча поменяло бы смысл при следующем переключении — см. тест ниже.
final class AddressRuleTests: XCTestCase {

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

    private func twoServers() throws -> [ConfigBuilder.Endpoint] {
        [.init(id: "srv-1", profile: try profile(1), enabled: true),
         .init(id: "srv-2", profile: try profile(2, host: "203.0.113.2", dns: false),
               enabled: true)]
    }

    private func root(_ b: ConfigBuilder) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: try b.buildJSON().data(using: .utf8)!)
            as? [String: Any] ?? [:]
    }

    // MARK: модель

    func testCodableRoundTripAndLegacyDecode() throws {
        let r = AddressRule(name: "Работа", domains: ["*.corp.example.net"],
                            cidrs: ["10.10.0.0/16"], serverID: "srv-1")
        let data = try JSONEncoder().encode([r])
        XCTAssertEqual(try JSONDecoder().decode([AddressRule].self, from: data), [r])
        // старый apps-файл без поля lists — не должен ронять декод
        let legacy = try JSONDecoder().decode([AddressRule].self, from: Data("[]".utf8))
        XCTAssertTrue(legacy.isEmpty)
    }

    // MARK: генерация правил

    func testMixedListEmitsTwoRules() {
        // K-1 (аудит 05.12): поля одного rule в sing-box соединены AND —
        // прежняя единая запись domain_suffix+ip_cidr срабатывала только при
        // одновременном матче, смешанный список молчал. Теперь два правила,
        // ключи только заполненные
        let l = AddressRule(name: "Смешанный", domains: ["example.com"],
                            cidrs: ["198.51.100.0/24"], serverID: "srv-1")
        let rules = l.routeRules(outbound: "list-0")
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules[0]["domain_suffix"] as? [String], ["example.com"])
        XCTAssertNil(rules[0]["ip_cidr"])
        XCTAssertEqual(rules[1]["ip_cidr"] as? [String], ["198.51.100.0/24"])
        XCTAssertNil(rules[1]["domain_suffix"])
        for r in rules {
            XCTAssertEqual(r["action"] as? String, "route")
            XCTAssertEqual(r["outbound"] as? String, "list-0")
        }
        // чисто доменный/чисто CIDR-списки — по одному правилу (без регресса)
        XCTAssertEqual(AddressRule(name: "d", domains: ["a.com"]).routeRules(outbound: "x").count, 1)
        XCTAssertEqual(AddressRule(name: "c", cidrs: ["10.0.0.0/8"]).routeRules(outbound: "x").count, 1)
        XCTAssertEqual(AddressRule(name: "e").routeRules(outbound: "x").count, 0)
    }

    func testRouteAndDNSRuleGeneration() throws {
        let l1 = AddressRule(name: "AI-список", domains: ["*.openai.com", "example.com"],
                             cidrs: [], serverID: "srv-1")
        let l2 = AddressRule(name: "Сеть офиса", domains: [],
                             cidrs: ["198.51.100.0/24"], serverID: "direct")
        let b = ConfigBuilder(servers: try twoServers(), apps: [], lists: [l1, l2],
                              gateway: "192.168.1.1")
        let obj = try root(b)
        let route = ((obj["route"] as? [String: Any])?["rules"] as? [[String: Any]]) ?? []
        let dns = (obj["dns"] as? [String: Any]) ?? [:]
        let dnsRules = (dns["rules"] as? [[String: Any]]) ?? []

        let r1 = route.first { ($0["outbound"] as? String) == "list-0" }
        XCTAssertNotNil(r1)
        // и wildcard, и голый домен -> domain_suffix (списочная семантика:
        // точное совпадение + поддомены; sing-box suffix включает exact)
        XCTAssertEqual(r1?["domain_suffix"] as? [String], ["openai.com", "example.com"])
        XCTAssertNil(r1?["ip_cidr"])

        let r2 = route.first { ($0["outbound"] as? String) == "list-1" }
        XCTAssertEqual(r2?["ip_cidr"] as? [String], ["198.51.100.0/24"])
        XCTAssertNil(r2?["domain_suffix"], "ключи только заполненные")

        // dns-правило — только доменным спискам; server = роль списка
        let d1 = dnsRules.first { ($0["server"] as? String) == "role-list-0" }
        XCTAssertNotNil(d1)
        XCTAssertEqual(d1?["domain_suffix"] as? [String], ["openai.com", "example.com"])
        XCTAssertFalse(dnsRules.contains { ($0["server"] as? String) == "role-list-1" },
                       "CIDR-списку dns-правило не нужно")
    }

    func testPriorityOrder() throws {
        let app = AppRule(name: "Chrome", path: "/A/Chrome.app/Contents/MacOS/Chrome",
                          bundlePath: "/A/Chrome.app")
        let list = AddressRule(name: "L", domains: ["corp.example.net"], serverID: "srv-2")
        let b = ConfigBuilder(servers: try twoServers(), apps: [app], lists: [list],
                              gateway: "192.168.1.1")
        let route = ((try root(b)["route"] as? [String: Any])?["rules"]
                     as? [[String: Any]]) ?? []
        let outs = route.compactMap { $0["outbound"] as? String }
        let apps_ = outs.firstIndex(of: "app-0")!, lists = outs.firstIndex(of: "list-0")!,
            ai = outs.firstIndex(of: ConfigBuilder.aiSelector)!,
            global = outs.firstIndex(of: ConfigBuilder.globalSelector)!
        XCTAssertLessThan(apps_, lists, "приложения важнее списков")
        XCTAssertLessThan(lists, ai, "списки важнее AI-страховки")
        XCTAssertLessThan(ai, global, "else — последний")

        let dnsRules = ((try root(b)["dns"] as? [String: Any])?["rules"]
                        as? [[String: Any]]) ?? []
        let d = dnsRules.compactMap { $0["server"] as? String }
        XCTAssertLessThan(d.firstIndex(of: "role-app-0")!, d.firstIndex(of: "role-list-0")!)
        XCTAssertLessThan(d.firstIndex(of: "role-list-0")!, d.firstIndex(of: "role-ai")!)
    }

    func testListSelectorDirectAllowed() throws {
        let b = ConfigBuilder(servers: try twoServers(), apps: [],
                              lists: [AddressRule(name: "L", domains: ["a.com"],
                                                  serverID: "direct")],
                              gateway: "192.168.1.1", globalChoice: "srv-1")
        let outs = ((try root(b)["outbounds"] as? [[String: Any]]) ?? [])
        let sel = outs.first { ($0["tag"] as? String) == "list-0" }
        XCTAssertEqual(sel?["default"] as? String, "direct",
                       "белый список: Direct — легитимный маршрут")
        XCTAssertEqual(sel?["outbounds"] as? [String],
                       ["srv-1", "srv-2", "block", "direct"],
                       "пул списков = серверы + block + direct")
    }

    func testSelectionSemantics() throws {
        // "" = авто (первый включённый), неизвестный/выключенный = block, direct = direct
        var eps = try twoServers()
        func sel(_ id: String) throws -> String {
            ConfigBuilder(servers: eps, apps: [],
                          lists: [AddressRule(name: "L", domains: ["a.com"], serverID: id)],
                          gateway: "192.168.1.1").selectionForList(
                AddressRule(name: "L", domains: ["a.com"], serverID: id))
        }
        XCTAssertEqual(try sel("srv-1"), "srv-1")
        XCTAssertEqual(try sel("direct"), "direct")
        XCTAssertEqual(try sel("srv-9"), "block")
        // тюрьма (ни одного включённого сервера): "" = block, НЕ direct —
        // контракт «либо туннель, либо тишина», явная побега = serverID
        // "direct" (тест ниже), авто-фолбэк в direct её бы дырявил (ревью ④ F-2)
        XCTAssertEqual(
            ConfigBuilder(servers: [], apps: [],
                          lists: [AddressRule(name: "L", domains: ["a.com"], serverID: "")],
                          gateway: "192.168.1.1")
                .selectionForList(AddressRule(name: "L", domains: ["a.com"], serverID: "")),
            "block", "авто в тюрьме = block")
        let off = [eps[0],
                   ConfigBuilder.Endpoint(id: "srv-2", profile: eps[1].profile, enabled: false)]
        XCTAssertEqual(
            ConfigBuilder(servers: off, apps: [],
                          lists: [AddressRule(name: "L", domains: ["a.com"], serverID: "srv-2")],
                          gateway: "192.168.1.1")
                .selectionForList(AddressRule(name: "L", domains: ["a.com"], serverID: "srv-2")),
            "block", "выключенный сервер -> block")
    }

    /// Битый CIDR роняет ядро FATAL на старте (netip.ParsePrefix в parse rule) —
    /// тот же класс, что hostname в DNS= (F-7). Мусор = «нет записи»: честнее
    /// потерять строку списка, чем весь туннель. Маска — только чистые ASCII
    /// цифры без лидирующих нулей: Swift Int() принимает "08"/"+8"/"-0",
    /// netip — нет (FATAL, ревью ④ F-1, сверено живым ядром).
    func testInvalidCIDRsAreDropped() throws {
        let l = AddressRule(name: "L", domains: [],
                            cidrs: ["10.0.0/8", "nnn", "192.168.0.0/33", "::/129",
                                    " 198.51.100.0/24 ", "fd00::/8", "::/0", "",
                                    "010.1.1.1/8", "256.0.0.1/8",
                                    "1.2.3.0/08", "1.2.3.0/00", "1.2.3.4/+8",
                                    "1.2.3.4/-0", "1.2.3.4/008", "1.2.3.4/99999999999999999999"],
                            serverID: "srv-1")
        XCTAssertEqual(l.normalizedCIDRs, ["198.51.100.0/24", "fd00::/8", "::/0"],
                       "зону fe80::1%en0/64 не выбрасываем — её принимает ядро")
        // только мусорные CIDR без доменов -> список пуст, ничего не эмитим
        let junk = AddressRule(name: "G", cidrs: ["10.0/8", "n/a"])
        XCTAssertTrue(junk.isEmpty)
        // смешанный: маршрут остаётся доменным, ip_cidr-ключа нет
        let mixed = AddressRule(name: "M", domains: ["a.com"], cidrs: ["10.0/8"],
                                serverID: "srv-1")
        let b = ConfigBuilder(servers: try twoServers(), apps: [], lists: [mixed],
                              gateway: "192.168.1.1")
        let route = ((try root(b)["route"] as? [String: Any])?["rules"]
                     as? [[String: Any]]) ?? []
        let r = route.first { ($0["outbound"] as? String) == "list-0" }
        XCTAssertNotNil(r)
        XCTAssertNil(r?["ip_cidr"], "выживший после фильтра пустой список ключа не даёт")
    }

    /// Голый IP-литерал = host-маршрут (живой ревью 02.12: пользователь ввёл
    /// «92.124.130.126», GUI заклеймил «битый», в ядро не ехало). v4 → /32,
    /// v6 → /128. В конфиг уходит КАНОНИЧЕСКАЯ форма с маской — ядро парсит
    /// netip.ParsePrefix, голый адрес без слэша для него FATAL. Строгость
    /// не ослабляется: «10.0.0»/«01.2.3.4»/«256...»/embedded-нули — и по
    /// маске, и без неё мусор.
    func testBareIPIsHostRoute() throws {
        let l = AddressRule(name: "L", cidrs: ["92.124.130.126", "2001:db8::1",
                                               "198.51.100.0/24", "10.0.0",
                                               "01.2.3.4", "256.0.0.1",
                                               "::ffff:01.2.3.4"],
                            serverID: "direct")
        XCTAssertEqual(l.normalizedCIDRs,
                       ["92.124.130.126/32", "2001:db8::1/128", "198.51.100.0/24"])
        XCTAssertEqual(l.droppedCIDRs,
                       ["10.0.0", "01.2.3.4", "256.0.0.1", "::ffff:01.2.3.4"])
        let rules = l.routeRules(outbound: "direct")
        let r = rules.first { $0["ip_cidr"] != nil }
        XCTAssertEqual(r?["ip_cidr"] as? [String],
                       ["92.124.130.126/32", "2001:db8::1/128", "198.51.100.0/24"],
                       "ядро обязано получить явную маску")
        // список из одного голого IP больше не «пуст» (раньше_ok-кнопка умирала)
        XCTAssertFalse(AddressRule(name: "h", cidrs: ["92.124.130.126"]).isEmpty)
    }

    /// G-9 (ревью 02.12): зона в ГОЛОМ виде (новый путь LR-39) — паритет с
    /// форком как у маскированной (тест 162+: «fe80::1%en0/64» жив): канон
    /// дополняет /128, embedded-нули в голой зоне дропаются тем же гейтом
    func testBareZoneAddressesCanonizeToHostWidth() throws {
        let l = AddressRule(name: "L", cidrs: ["fe80::1%en0", "::ffff:1.2.3.4%zz",
                                               "::ffff:01.2.3.4%en0"], serverID: "direct")
        XCTAssertEqual(l.normalizedCIDRs, ["fe80::1%en0/128", "::ffff:1.2.3.4%zz/128"])
        XCTAssertEqual(l.droppedCIDRs, ["::ffff:01.2.3.4%en0"],
                       "ведущие нули embedded-v4 — мусор и без маски")
    }

    /// embedded dotted-v4 внутри IPv6: Darwin IPv6Address принимает ведущие
    /// нули октетов (::ffff:01.2.3.4), а netip ядра FATAL-ит (revью CIDR F-1,
    /// эмпирика box run rc=1 на 11 вариантах) — фильтр обязан дропать
    func testEmbeddedIPv4LeadingZerosDropped() {
        for bad in ["::ffff:01.2.3.4/120", "::01.2.3.4/127", "64:ff9b::01.2.3.4/96",
                    "1:2:3:4:5:6:07.8.9.10/64", "::ffff:1.02.3.4/120",
                    "::ffff:00.1.2.3/120", "::ffff:01.2.3.4%en0/120"] {
            XCTAssertFalse(AddressRule.validCIDR(bad), bad)
        }
        // контроль: то же без нулей живёт; зона проходит — AWG-форк срезает
        // %... до парсинга (box check rc=0), чистый netip с Go 1.21 отвергает
        for good in ["::ffff:1.2.3.4/120", "::1.2.3.4/127", "64:ff9b::1.2.3.4/96",
                     "::ffff:1.2.3.4%en0/120", "::ffff:1.2.3.4%zz/120"] {
            XCTAssertTrue(AddressRule.validCIDR(good), good)
        }
    }

    /// автоподключение на boot: «авто» ("") и direct НЕ считаются привязкой.
    /// Иначе список/приложение на «Авто» наполняет bound пустой строкой,
    /// фолбэк «включить первый» глушится, и после рестарта не включается
    /// ничего (ревью lists L-3)
    func testAutoConnectBoundIgnoresAutoAndDirect() {
        let apps = [AppRule(name: "a", path: "/a", serverID: ""),
                    AppRule(name: "b", path: "/b", serverID: "srv-2"),
                    AppRule(name: "c", path: "/c", isCLI: true, serverID: "direct")]
        let lists = [AddressRule(name: "L1", domains: ["a.com"], serverID: ""),
                     AddressRule(name: "L2", domains: ["b.com"], serverID: "srv-1"),
                     AddressRule(name: "L3", domains: ["c.com"], serverID: "direct")]
        XCTAssertEqual(ConfigBuilder.autoConnectBoundServerIDs(apps: apps, lists: lists),
                       ["srv-1", "srv-2"])
        // одни «авто» -> пустое множество -> фолбэк «первый сервер» жив
        XCTAssertTrue(ConfigBuilder.autoConnectBoundServerIDs(
            apps: [AppRule(name: "a", path: "/a", serverID: "")],
            lists: [AddressRule(name: "L", domains: ["a.com"])]).isEmpty)
    }

    func testEmptyListEmitsNothing() throws {
        let b = ConfigBuilder(servers: try twoServers(), apps: [],
                              lists: [AddressRule(name: "пустой", serverID: "srv-1")],
                              gateway: "192.168.1.1")
        let obj = try root(b)
        XCTAssertFalse(((obj["outbounds"] as? [[String: Any]]) ?? [])
            .contains { ($0["tag"] as? String) == "list-0" },
            "правило без критериев матчит всё — запрещено")
        // нумерация не сдвигается: второй список остаётся list-1
        let b2 = ConfigBuilder(servers: try twoServers(), apps: [],
                               lists: [AddressRule(name: "пустой", serverID: "srv-1"),
                                       AddressRule(name: "рабочий", domains: ["a.com"],
                                                   serverID: "srv-1")],
                               gateway: "192.168.1.1")
        XCTAssertFalse(((try root(b2)["outbounds"] as? [[String: Any]]) ?? [])
            .contains { ($0["tag"] as? String) == "list-0" })
        XCTAssertTrue(((try root(b2)["outbounds"] as? [[String: Any]]) ?? [])
            .contains { ($0["tag"] as? String) == "list-1" })
    }

    /// CIDR-only списку dns-роль не нужна (dnsRule=nil) — эмитировать её
    /// «на всякий случай» = висящий тег в rolesHash/hot-поверхности (ревью ④ F-5)
    func testNoOrphanDNSRoleForCIDROnlyList() throws {
        let b = ConfigBuilder(servers: try twoServers(), apps: [],
                              lists: [AddressRule(name: "W", cidrs: ["198.51.100.0/24"],
                                                  serverID: "direct"),
                                      AddressRule(name: "D", domains: ["a.com"],
                                                  serverID: "srv-1")],
                              gateway: "192.168.1.1")
        let dnsServers = (((try root(b)["dns"] as? [String: Any])?["servers"])
                          as? [[String: Any]]) ?? []
        XCTAssertFalse(dnsServers.contains { ($0["tag"] as? String) == "role-list-0" },
                       "CIDR-only: тела роли нет")
        XCTAssertTrue(dnsServers.contains { ($0["tag"] as? String) == "role-list-1" },
                      "доменному — есть (нумерация не сдвигается)")
    }

    /// Дубли (в т.ч. после нормализации *.a.com/a.com/A.COM) схлопиваются —
    /// конфиг чище, семантика та же (ревью ④ F-4)
    func testDuplicateDomainsCollapse() throws {
        let l = AddressRule(name: "L", domains: ["a.com", "A.COM", "*.a.com", ".a.com",
                                                 "a.com", "b.net"],
                            serverID: "srv-1")
        XCTAssertEqual(l.normalizedDomains, ["a.com", "b.net"])
    }

    /// \n из вставленного из буфера текста (трим был по .whitespaces — \n не
    /// резался, «мусор, который никогда не сматчится», ревью ④ F-3)
    func testNewlineWhitespaceTrimmed() throws {
        let l = AddressRule(name: "L", domains: ["a.com\n", "\tB.NET "],
                            cidrs: ["\n10.0.0.0/8\t"], serverID: "srv-1")
        XCTAssertEqual(l.normalizedDomains, ["a.com", "b.net"])
        XCTAssertEqual(l.normalizedCIDRs, ["10.0.0.0/8"])
    }

    /// Персист — враг внешний: битый тип id в JSON не должен ронять декод
    /// всего массива (ревью ④ F-6); «изменилось?» по Equatable не сравниваем нигде
    func testLenientDecodeSurvivesGarbage() throws {
        let data = Data("""
        [{"id": 5, "name": "L", "domains": "не-массив", "serverID": "srv-1"}]
        """.utf8)
        let lists = try JSONDecoder().decode([AddressRule].self, from: data)
        XCTAssertEqual(lists.count, 1)
        XCTAssertEqual(lists[0].name, "L")
        XCTAssertEqual(lists[0].serverID, "srv-1")
        XCTAssertTrue(lists[0].domains.isEmpty)
    }

    // MARK: хэши (structural vs hot)

    func testListMembershipIsStructuralSelectionIsHot() throws {
        let eps = try twoServers()
        let one = ConfigBuilder(servers: eps, apps: [],
                                lists: [AddressRule(name: "L", domains: ["a.com"],
                                                    serverID: "srv-1")],
                                gateway: "192.168.1.1")
        let other = ConfigBuilder(servers: eps, apps: [],
                                  lists: [AddressRule(name: "L", domains: ["a.com"],
                                                      serverID: "srv-2")],
                                  gateway: "192.168.1.1")
        XCTAssertEqual(ConfigBuilder.structuralHash(of: try one.buildJSON()),
                       ConfigBuilder.structuralHash(of: try other.buildJSON()),
                       "смена сервера списка = hot (default селектора + тело роли)")
        guard case .hot(let toTunnel, let toProvider) = ConfigBuilder.roleSwapPlan(
            appliedJSON: try one.buildJSON(), newJSON: try other.buildJSON())
        else { return XCTFail("role-list должен попадать в hot-план свапов") }
        XCTAssertTrue((toTunnel + toProvider).contains {
            $0.tag == ConfigBuilder.dnsRoleList(listIndex: 0) },
                      "смена сервера списка свалит роль role-list-0")
        let none = ConfigBuilder(servers: eps, apps: [], lists: [], gateway: "192.168.1.1")
        XCTAssertNotEqual(ConfigBuilder.structuralHash(of: try one.buildJSON()),
                          ConfigBuilder.structuralHash(of: try none.buildJSON()),
                          "добавление списка = структура (новые теги/правила)")
    }

    /// Дедуп с else НЕ делаем (осознанно): globalChoice меняется hot, и
    /// выброшенное правило при смене else поехало бы за ним молча.
    func testNoDedupWithElse() throws {
        let eps = try twoServers()
        let list = AddressRule(name: "L", domains: ["a.com"], serverID: "srv-1")
        let b = ConfigBuilder(servers: eps, apps: [], lists: [list],
                              gateway: "192.168.1.1", globalChoice: "srv-1")
        XCTAssertTrue(((try root(b)["route"] as? [String: Any])?["rules"]
            as? [[String: Any]] ?? []).contains { ($0["outbound"] as? String) == "list-0" },
            "список совпадает с else — правило всё равно на месте")
    }

    func testPrisonAndRoleBodies() throws {
        // тюрьма: неизвестный сервер -> block-тело роли, default селектора block
        let b = ConfigBuilder(servers: [], apps: [],
                              lists: [AddressRule(name: "L", domains: ["a.com"],
                                                  serverID: "srv-1")],
                              gateway: "192.168.1.1")
        let obj = try root(b)
        let dns = (obj["dns"] as? [String: Any]) ?? [:]
        let body = ((dns["servers"] as? [[String: Any]]) ?? [])
            .first { ($0["tag"] as? String) == "role-list-0" }
        XCTAssertEqual(body?["detour"] as? String, "block")
        // «авто» в тюрьме — тоже block (не direct: контракт «либо туннель,
        // либо тишина», ревью ④ F-2)
        let auto = ConfigBuilder(servers: [], apps: [],
                                 lists: [AddressRule(name: "A", domains: ["a.com"],
                                                     serverID: "")],
                                 gateway: "192.168.1.1")
        let dnsA = (try root(auto)["dns"] as? [String: Any]) ?? [:]
        let bodyA = ((dnsA["servers"] as? [[String: Any]]) ?? [])
            .first { ($0["tag"] as? String) == "role-list-0" }
        XCTAssertEqual(bodyA?["detour"] as? String, "block")
        // direct-список в тюрьме живёт: роль = роутер, селектор = direct
        let wd = ConfigBuilder(servers: [], apps: [],
                               lists: [AddressRule(name: "W", domains: ["a.com"],
                                                   serverID: "direct")],
                               gateway: "192.168.1.1")
        let dnsW = (try root(wd)["dns"] as? [String: Any]) ?? [:]
        let bodyW = ((dnsW["servers"] as? [[String: Any]]) ?? [])
            .first { ($0["tag"] as? String) == "role-list-0" }
        XCTAssertEqual(bodyW?["server"] as? String, "192.168.1.1")
        XCTAssertNil(bodyW?["detour"])
    }
}
