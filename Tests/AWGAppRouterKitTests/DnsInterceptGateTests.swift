import XCTest
@testable import AWGAppRouterKit

/// Галочка «перехват системного DNS» (решение хостки после ревью PR #1):
/// поведение P-12 (fakeip-сервер ядра, последние dns.rules перехвата,
/// route-правила `resolve`, experimental.cache_file) включается ТОЛЬКО при
/// dnsIntercept = true. Выключенный флаг = семантика v1.5.2 для пользователя
/// с честным роутером: ядро не раздаёт fake-адреси системному резолверу и не
/// держит стор. Всё остальное (P-14: правило fake-IP роутера → direct,
/// LAN-суффиксы, sniff_override_destination; prison-адрес) остаётся
/// безусловным — оно безопасно и в выключенном режиме.
final class DnsInterceptGateTests: XCTestCase {

    private func conf() -> String {
        """
        [Interface]
        PrivateKey = rc6dMoHMOV7YmgT1u4bShwJTH4gt+ZQeERsIRfnou84=
        Address = 10.8.1.4/32
        DNS = 172.29.172.254
        MTU = 1420

        [Peer]
        PublicKey = RPAMt8K1rgm6gV0WM7vlh/sUk8jn953yMf65HZ8LsLw=
        PresharedKey = jLv+g4pVQQ+N04COKlUyCeAttms38cD/XBll4tOFD5s=
        Endpoint = 203.0.113.1:31101
        PersistentKeepalive = 25
        """
    }

    private func builder(dnsIntercept: Bool, apps: [AppRule] = []) throws -> ConfigBuilder {
        ConfigBuilder(servers: [.init(id: "srv-1",
                                      profile: try ConfParser.parse(text: conf(), name: "s1"),
                                      enabled: true)],
                      apps: apps, gateway: "192.168.1.1",
                      dnsIntercept: dnsIntercept)
    }

    private func root(_ b: ConfigBuilder) throws -> [String: Any] {
        try JSONSerialization.jsonObject(
            with: try b.buildJSON().data(using: .utf8)!) as! [String: Any]
    }

    private func dnsRules(_ r: [String: Any]) -> [[String: Any]] {
        ((r["dns"] as? [String: Any])?["rules"] as? [[String: Any]]) ?? []
    }

    private func routeRules(_ r: [String: Any]) -> [[String: Any]] {
        ((r["route"] as? [String: Any])?["rules"] as? [[String: Any]]) ?? []
    }

    private func chrome() -> AppRule {
        AppRule(name: "Chrome",
                path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                bundlePath: "/Applications/Google Chrome.app")
    }

    // ---- выключенный флаг: ни одного артефакта P-12 ----

    func testOFF_NoFakeIPServersAndRules() throws {
        let r = try root(try builder(dnsIntercept: false, apps: [chrome()]))
        let servers = ((r["dns"] as? [String: Any])?["servers"] as? [[String: Any]]) ?? []
        XCTAssertFalse(servers.contains { ($0["tag"] as? String) == ConfigBuilder.fakeipTag },
                       "fakeip-сервер эмитится только при включённом перехвате")
        let rules = dnsRules(r)
        XCTAssertFalse(rules.contains { ($0["server"] as? String) == ConfigBuilder.fakeipTag },
                       "dns-правило на fakeip только при включённом перехвате")
        XCTAssertFalse(rules.contains { ($0["action"] as? String) == "predefined" },
                       "predefined (пустой ответ AAAA/HTTPS) только при включённом перехвате")
        XCTAssertFalse(rules.contains { ($0["process_name"] as? [String]) == ["mDNSResponder"] },
                       "правил системного резолвера нет вовсе")
    }

    func testOFF_NoResolveRouteRulesAndNoCacheFile() throws {
        let r = try root(try builder(dnsIntercept: false, apps: [chrome()]))
        XCTAssertFalse(routeRules(r).contains { ($0["action"] as? String) == "resolve" },
                       "resolve резолвит из fakeip-стора — без стора правила быть не должно")
        let exp = r["experimental"] as? [String: Any]
        XCTAssertNil(exp?["cache_file"],
                     "cache_file.store_fakeip персистит стор перехвата; без перехвата он мёртвый груз")
    }

    /// Выключенный перехват НЕ отключает P-14: правило роутерского fake-IP,
    /// LAN-суффиксы и SNI-назначение нужны и в v1.5.2-режиме (случай коллеги
    /// «всё через роутер» живёт именно на них).
    func testOFF_KeepsP14UnconditionalParts() throws {
        let r = try root(try builder(dnsIntercept: false, apps: [chrome()]))
        let rules = routeRules(r)
        XCTAssertTrue(rules.contains {
            ($0["action"] as? String) == "route" && ($0["outbound"] as? String) == "direct"
                && ($0["ip_cidr"] as? [String]) == [ConfigBuilder.routerFakeIPCIDR]
        }, "fake-IP роутера → direct остаётся")
        XCTAssertTrue(rules.contains {
            ($0["domain_suffix"] as? [String]) == ConfigBuilder.lanDomainSuffixes
        }, "LAN-суффиксы → direct остаются")
        // tun-инбаунд — единственный inbound этой сборки
        let inbound = ((r["inbounds"] as? [[String: Any]])?.first) ?? [:]
        XCTAssertEqual(inbound["type"] as? String, "tun")
        XCTAssertEqual(inbound["sniff_override_destination"] as? Bool, true,
                       "назначение по SNI/Host — P-14, безусловное")
    }

    private func json(_ b: ConfigBuilder) throws -> String { try b.buildJSON() }

    // ---- включённый флаг: всё поведение PR на месте ----

    func testON_EmitsFullIntercept() throws {
        let r = try root(try builder(dnsIntercept: true, apps: [chrome()]))
        let servers = ((r["dns"] as? [String: Any])?["servers"] as? [[String: Any]]) ?? []
        let fake = servers.first { ($0["tag"] as? String) == ConfigBuilder.fakeipTag }
        XCTAssertEqual(fake?["type"] as? String, "fakeip")
        XCTAssertEqual(fake?["inet4_range"] as? String, ConfigBuilder.fakeipV4Range)
        let rules = dnsRules(r)
        XCTAssertEqual(rules.last?["action"] as? String, "predefined")
        let fakeA = rules.filter { ($0["server"] as? String) == ConfigBuilder.fakeipTag }
        XCTAssertEqual(fakeA.count, 1)
        XCTAssertEqual(fakeA.first?["query_type"] as? [String], ["A"])
        XCTAssertTrue(routeRules(r).contains { ($0["action"] as? String) == "resolve" })
        let cache = (r["experimental"] as? [String: Any])?["cache_file"] as? [String: Any]
        XCTAssertEqual(cache?["enabled"] as? Bool, true)
        XCTAssertEqual(cache?["store_fakeip"] as? Bool, true)
    }

    // ---- переключение флага = структурный рестарт ----

    func testToggleChangesStructuralHash() throws {
        let off = try ConfigBuilder.structuralHash(of: json(try builder(dnsIntercept: false,
                                                                        apps: [chrome()])))
        let on = try ConfigBuilder.structuralHash(of: json(try builder(dnsIntercept: true,
                                                                       apps: [chrome()])))
        XCTAssertNotNil(off); XCTAssertNotNil(on)
        XCTAssertNotEqual(off, on,
                          "смена флага меняет состав конфига — демон обязан перезапустить ядро")
    }
}
