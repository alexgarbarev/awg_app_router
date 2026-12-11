import XCTest
@testable import AWGAppRouterKit

/// Страж «ссылки ⊂ эмитированные теги». Доказано руками (30.11, ревью ②):
/// `awgapprouter-box check` ПРОПУСКАЕТ висячие dns.final/dns.servers.detour
/// (rc=0, падение только на Start: «default DNS server not found»). Значит
/// golden-тест на ядре инвариант не сторожит, а на нём держится вся leak-модель
/// «route = DNS» (final ссылается на роль — роль обязана существовать).
/// Здесь: чистый JSON-скан по широкой матрице состояний.
final class ConfigReferenceTests: XCTestCase {

    private func conf(dns: String?) -> String {
        """
        [Interface]
        PrivateKey = rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=
        Address = 10.8.1.4/32
        \(dns.map { "DNS = \($0)" } ?? "")
        MTU = 1420

        [Peer]
        PublicKey = RPAMt8K1rgm6gV0WM7vlh/sUk8jn953yMf65HZ8LsLw=
        PresharedKey = jLv+g4pVQQ+N04COKlUyCeAttms38cD/XBll4tOFD5s=
        Endpoint = 203.0.113.1:31101
        PersistentKeepalive = 25
        """
    }

    private func endpoint(_ n: Int, dns: String?, enabled: Bool) throws
        -> ConfigBuilder.Endpoint {
        .init(id: "srv-\(n)",
              profile: try ConfParser.parse(text: conf(dns: dns), name: "s\(n)"),
              enabled: enabled)
    }

    /// Широкая матрица: состав серверов (пусто/1/2, вкл/выкл, DNS есть/нет/
    /// hostname-мусор) × глобальный выбор (""/direct/существующий/выключенный/
    /// неизвестный) × приложения (нет/GUI/CLI/перы на разные серверы).
    func testAllTagReferencesResolve() throws {
        var builders: [(String, ConfigBuilder)] = []
        let appsSets: [(String, [AppRule])] = [
            ("без-приложений", []),
            ("gui", [AppRule(name: "Chrome", path: "/A/Google Chrome.app/Contents/MacOS/Google Chrome",
                             bundlePath: "/A/Google Chrome.app")]),
            ("cli-на-srv2", [AppRule(name: "cla", path: "/opt/bin/cla", isCLI: true, serverID: "srv-2")]),
            ("мёртвый-пин", [AppRule(name: "Claude", path: "/A/Claude.app/Contents/MacOS/Claude",
                                     bundlePath: "/A/Claude.app", serverID: "srv-9")]),
        ]
        let serverSets: [(String, [ConfigBuilder.Endpoint])] = [
            ("пусто", []),
            ("один-вкл-dns", [try endpoint(1, dns: "172.29.172.254", enabled: true)]),
            ("один-выкл-dns", [try endpoint(1, dns: "172.29.172.254", enabled: false)]),
            ("один-без-dns", [try endpoint(1, dns: nil, enabled: true)]),
            ("один-hostname-dns", [try endpoint(1, dns: "ns.example.com", enabled: true)]),
            ("два-микс", [try endpoint(1, dns: "172.29.172.254", enabled: true),
                          try endpoint(2, dns: nil, enabled: false)]),
        ]
        // шаг ④: списки — доменные/CIDR/direct/мёртвый-пин
        let listSets: [(String, [AddressRule])] = [
            ("без-списков", []),
            ("домен-srv1", [AddressRule(name: "L", domains: ["*.a.com", "b.net"],
                                        serverID: "srv-1")]),
            ("cidr-direct", [AddressRule(name: "W", domains: [], cidrs: ["198.51.100.0/24"],
                                         serverID: "direct")]),
            ("мёртвый-пин", [AddressRule(name: "D", domains: ["c.io"], serverID: "srv-9")]),
        ]
        for (sn, eps) in serverSets {
            for (an, apps) in appsSets {
                for (ln, lists) in listSets {
                    for g in ["", "direct", "srv-1", "srv-2", "srv-9"] {
                        builders.append(("\(sn)/\(an)/\(ln)/g=\(g)",
                                         ConfigBuilder(servers: eps, apps: apps, lists: lists,
                                                       gateway: "192.168.1.1", globalChoice: g)))
                        // галочка перехвата: fakeip/predefined/resolve-правила —
                        // тот же контракт «нет висячих ссылок»
                        builders.append(("\(sn)/\(an)/\(ln)/g=\(g)/dns-i",
                                         ConfigBuilder(servers: eps, apps: apps, lists: lists,
                                                       gateway: "192.168.1.1", globalChoice: g,
                                                       dnsIntercept: true)))
                    }
                }
            }
        }
        for (name, b) in builders {
            let obj = try JSONSerialization.jsonObject(
                with: try b.buildJSON().data(using: .utf8)!) as! [String: Any]
            let outs = (obj["outbounds"] as? [[String: Any]]) ?? []
            var outboundTags = Set(outs.compactMap { $0["tag"] as? String })
            outboundTags.insert("block")   // зарезервирован ядром без outbounds-записи
            // urltest ссылается на ENDPOINT'ы (awg — endpoint, не outbound — модель v13)
            let referrable = outboundTags.union(
                Set(((obj["endpoints"] as? [[String: Any]]) ?? [])
                    .compactMap { $0["tag"] as? String }))
            let dns = obj["dns"] as? [String: Any] ?? [:]
            let dnsServers = (dns["servers"] as? [[String: Any]]) ?? []
            let dnsTags = Set(dnsServers.compactMap { $0["tag"] as? String })

            // 1. final существует
            let final = dns["final"] as? String
            XCTAssertNotNil(final, "\(name): нет dns.final")
            XCTAssertTrue(dnsTags.contains(final ?? ""), "\(name): final=\(final!) висячий")
            XCTAssertTrue(dnsTags.contains("role-final"), "\(name): нет role-final тела")
            // 2. dns.rules: route обязан иметь server, и он существует
            for r in (dns["rules"] as? [[String: Any]]) ?? [] {
                if (r["action"] as? String) == "route" {
                    let s = r["server"] as? String
                    XCTAssertNotNil(s, "\(name): dns.rule без server")
                    XCTAssertTrue(dnsTags.contains(s ?? ""), "\(name): dns.rule server=\(s!) висячий")
                }
            }
            // 3. detour'ы dns-серверов указывают в существующие outbounds
            for s in dnsServers {
                if let d = s["detour"] as? String {
                    XCTAssertTrue(outboundTags.contains(d),
                                  "\(name): dns/\(s["tag"] ?? "?") detour=\(d) висячий")
                }
            }
            // 4. outbounds: uses/default/own detour — существующие теги
            for ob in outs {
                let uses = (ob["outbounds"] as? [String]) ?? []
                for u in uses {
                    XCTAssertTrue(referrable.contains(u),
                                  "\(name): \(ob["tag"] ?? "?") uses несуществующий \(u)")
                }
                if let d = ob["default"] as? String {
                    XCTAssertTrue(uses.contains(d), "\(name): default=\(d) вне uses \(ob["tag"] ?? "?")")
                }
                if let d = ob["detour"] as? String {
                    XCTAssertTrue(outboundTags.contains(d),
                                  "\(name): \(ob["tag"] ?? "?") detour=\(d) висячий")
                }
            }
            // 5. route.rules — только существующие outbound-теги
            for r in ((obj["route"] as? [String: Any])?["rules"] as? [[String: Any]]) ?? [] {
                if let o = r["outbound"] as? String {
                    XCTAssertTrue(outboundTags.contains(o),
                                  "\(name): route rule outbound=\(o) висячий")
                }
            }
            // 6. route.rules: resolve (P-12) обязан ссылаться на существующий DNS-тег
            for r in ((obj["route"] as? [String: Any])?["rules"] as? [[String: Any]]) ?? [] {
                if (r["action"] as? String) == "resolve" {
                    let s = r["server"] as? String
                    XCTAssertNotNil(s, "\(name): resolve-правило без server")
                    XCTAssertTrue(dnsTags.contains(s ?? ""),
                                  "\(name): resolve server=\(s ?? "?") висячий")
                }
            }
        }
    }

    /// Мусорный hostname в DNS= профиля не должен уезжать в конфиг: sing-box
    /// с server=hostname и без address_resolver падает на старте, а молчаливый
    /// fallback 1.1.1.1 через urltest сервера соответствует «route = DNS».
    func testHostnameProfileDNSFallsBackToPublic() throws {
        let ep = try endpoint(1, dns: "ns.example.com", enabled: true)
        let b = ConfigBuilder(servers: [ep], apps: [], gateway: "192.168.1.1",
                              globalChoice: "srv-1")
        let obj = try JSONSerialization.jsonObject(
            with: try b.buildJSON().data(using: .utf8)!) as! [String: Any]
        let servers = ((obj["dns"] as? [String: Any])?["servers"] as? [[String: Any]]) ?? []
        for tag in ["dns-1", "role-final", "role-ai"] {
            let e = servers.first { ($0["tag"] as? String) == tag }
            XCTAssertEqual(e?["server"] as? String, "1.1.1.1", "\(tag) не должен резолвить hostname")
            XCTAssertEqual(e?["detour"] as? String, "srv-1", "\(tag) обязан ехать через туннель")
        }
    }

    func testResolvableDNSLiteralOnly() {
        XCTAssertEqual(ConfigBuilder.resolvableDNS("172.29.172.254"), "172.29.172.254")
        XCTAssertEqual(ConfigBuilder.resolvableDNS("fd00::1"), "fd00::1")
        XCTAssertNil(ConfigBuilder.resolvableDNS(""))
        XCTAssertNil(ConfigBuilder.resolvableDNS("ns.example.com"))
        XCTAssertNil(ConfigBuilder.resolvableDNS("999.1.1.1"))
        XCTAssertNil(ConfigBuilder.resolvableDNS("1.1.1.1/24"))
    }
}
