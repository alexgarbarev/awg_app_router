import XCTest
@testable import AWGAppRouterKit

/// P-12 (DNS-перехват системного резолвера): mDNSResponder получает от ядра
/// fakeip на A и пустой ответ на AAAA/HTTPS, а route-правила `resolve`
/// резолвят домен из fakeip-стора ролью приложения. Правила системного
/// резолвера — последние в dns.rules: всё, что не сматчили приложения, списки
/// и AI-страховка, отвечаем сами (в роутер запрос не уходит).
final class FakeIPDNSTests: XCTestCase {

    private func conf(host: String = "203.0.113.1") -> String {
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

    private func profile(_ n: Int) throws -> AWGProfile {
        try ConfParser.parse(text: conf(), name: "s\(n)")
    }

    private func builder(apps: [AppRule] = [], dnsIntercept: Bool = true) throws -> ConfigBuilder {
        ConfigBuilder(servers: [.init(id: "srv-1", profile: try profile(1), enabled: true)],
                      apps: apps, gateway: "192.168.1.1", dnsIntercept: dnsIntercept)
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

    /// Диапазон IPv4-CIDR: (первый адрес, последний адрес) в UInt32
    private func ipv4Range(_ cidr: String) -> (UInt32, UInt32)? {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let bits = UInt32(parts[1]), bits <= 32 else { return nil }
        let octets = parts[0].split(separator: ".").compactMap { UInt32($0) }
        guard octets.count == 4, octets.allSatisfy({ $0 <= 255 }) else { return nil }
        let first = (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]
        let size = bits == 0 ? UInt32.max : (UInt32(1) << (32 - bits)) - 1
        return (first, first &+ size)
    }

    private func disjoint(_ a: (UInt32, UInt32), _ b: (UInt32, UInt32)) -> Bool {
        a.1 < b.0 || b.1 < a.0
    }

    /// Пул fakeip — сервер ядра, без v6-диапазона (v6 в наш tun не входит)
    func testFakeIPServerPresent() throws {
        let dns = try root(try builder())["dns"] as! [String: Any]
        let servers = dns["servers"] as! [[String: Any]]
        let fake = servers.first { ($0["tag"] as? String) == ConfigBuilder.fakeipTag }
        XCTAssertEqual(fake?["type"] as? String, "fakeip")
        XCTAssertEqual(fake?["inet4_range"] as? String, "198.42.0.0/15")
        XCTAssertNil(fake?["inet6_range"], "v6-пула нет: tun без IPv6-адреса и v6-маршрута")
    }

    /// Правила системного резолвера — последние: сначала приложения/списки/AI,
    /// и только то, что они не сматчили, отвечаем сами
    func testSystemResolverRulesAreLast() throws {
        let rules = dnsRules(try root(try builder(apps: [chrome()])))
        XCTAssertGreaterThanOrEqual(rules.count, 3)
        let fake = rules[rules.count - 2]
        let empty = rules[rules.count - 1]
        XCTAssertEqual(fake["action"] as? String, "route")
        XCTAssertEqual(fake["server"] as? String, ConfigBuilder.fakeipTag)
        XCTAssertEqual(fake["process_name"] as? [String], ["mDNSResponder"])
        XCTAssertEqual(fake["query_type"] as? [String], ["A"])
        XCTAssertEqual(empty["action"] as? String, "predefined")
        XCTAssertEqual(empty["rcode"] as? String, "NOERROR")
        XCTAssertEqual(empty["process_name"] as? [String], ["mDNSResponder"])
        XCTAssertEqual(empty["query_type"] as? [String], ["AAAA", "HTTPS"])
        XCTAssertNil(empty["server"])
        XCTAssertEqual(rules.filter { ($0["server"] as? String) == ConfigBuilder.fakeipTag }.count, 1,
                       "перехват — последний рубеж: раньше него правил на fakeip нет")
    }

    /// resolve ДО route (route терминален) и с теми же процессными условиями
    func testResolvePrecedesRouteAndMirrorsConditions() throws {
        let cla = AppRule(name: "cla", path: "/opt/homebrew/bin/cla", isCLI: true,
                          processTree: true)
        let exact = AppRule(name: "solo", path: "/usr/local/bin/solo", includeChildren: false)
        let apps = [chrome(), cla, exact]
        let rules = routeRules(try root(try builder(apps: apps)))
        for (i, _) in apps.enumerated() {
            let role = ConfigBuilder.dnsRoleApp(appIndex: i)
            let ri = rules.firstIndex {
                ($0["action"] as? String) == "resolve" && ($0["server"] as? String) == role
            }
            let ti = rules.firstIndex { ($0["outbound"] as? String) == "app-\(i)" }
            guard let ri, let ti else { return XCTFail("app-\(i): нет resolve или route правила") }
            XCTAssertLessThan(ri, ti, "app-\(i): resolve обязан идти ДО route (route терминален)")
            let resolve = rules[ri], route = rules[ti]
            for key in ["process_name", "process_path", "process_path_regex"] {
                XCTAssertEqual(resolve[key] as? String, route[key] as? String,
                               "app-\(i): resolve/route условие \(key) разъехалось")
            }
            XCTAssertEqual(resolve["process_chain_regex"] as? [String],
                           route["process_chain_regex"] as? [String],
                           "app-\(i): resolve/route дерево разъехалось")
        }
        XCTAssertEqual(rules.filter {
            ($0["action"] as? String) == "resolve"
                && ($0["server"] as? String) == ConfigBuilder.dnsRoleApp(appIndex: 1)
        }.count, 2, "дерево: resolve-правило цепочки тоже обязано быть")
    }

    /// Выключенная строка (LR-25) не эмитит ни route, ни resolve
    func testDisabledAppEmitsNoResolve() throws {
        var app = chrome()
        app.enabled = false
        let rules = routeRules(try root(try builder(apps: [app])))
        XCTAssertFalse(rules.contains { ($0["action"] as? String) == "resolve" })
    }

    /// P-14: назначение соединения — по SNI/Host. В этой сборке ядра
    /// sniff_override_destination действует только в паре с legacy-полем
    /// sniff (живая проба 10.12: без него назначение остаётся fake-адресом).
    func testTunInboundSniffsAndOverridesDestination() throws {
        let inbounds = try root(try builder())["inbounds"] as! [[String: Any]]
        let tun = inbounds.first { ($0["type"] as? String) == "tun" }
        XCTAssertEqual(tun?["sniff"] as? Bool, true)
        XCTAssertEqual(tun?["sniff_override_destination"] as? Bool, true)
    }

    /// P-14: fake-IP роутера — напрямую и ДО правил приложений: адрес знает
    /// только роутер, в туннеле он не маршрутизируется
    func testRouterFakeIPGoesDirectBeforeAppRules() throws {
        XCTAssertEqual(ConfigBuilder.routerFakeIPCIDR, "198.18.0.0/15")
        XCTAssertNotEqual(ConfigBuilder.routerFakeIPCIDR, ConfigBuilder.fakeipV4Range)
        let rules = routeRules(try root(try builder(apps: [chrome()])))
        let idx = rules.firstIndex {
            ($0["action"] as? String) == "route"
                && ($0["outbound"] as? String) == "direct"
                && ($0["ip_cidr"] as? [String]) == [ConfigBuilder.routerFakeIPCIDR]
        }
        let resolveIdx = rules.firstIndex { ($0["action"] as? String) == "resolve" }
        let appIdx = rules.firstIndex { ($0["outbound"] as? String) == "app-0" }
        guard let idx, let resolveIdx, let appIdx else {
            return XCTFail("нет правила роутерного fake-IP или правил приложения")
        }
        XCTAssertLessThan(idx, resolveIdx)
        XCTAssertLessThan(idx, appIdx)
    }

    /// P-14: адрес tun в тюрьме не должен попадать ни в наш fakeip-пул, ни в
    /// fake-IP роутера — иначе чужой fake-адрес упрётся в наш собственный tun
    /// F-1: наш пул и пул роутера не пересекаются. Пересечение = адрес роутера
    /// попадает в наш диапазон, и ядро убивает соединение как «missing fakeip
    /// record» ДО вычисления правил — правило «fake-IP роутера → direct» его
    /// не спасает
    func testFakePoolsDoNotIntersect() throws {
        let ours = try XCTUnwrap(ipv4Range(ConfigBuilder.fakeipV4Range))
        let router = try XCTUnwrap(ipv4Range(ConfigBuilder.routerFakeIPCIDR))
        XCTAssertTrue(disjoint(ours, router),
                      "\(ConfigBuilder.fakeipV4Range) пересекается с \(ConfigBuilder.routerFakeIPCIDR)")
        // контроль метода: прежняя пара F-1 (198.19.0.0/16 внутри 198.18.0.0/15) пересекается
        let oldOurs = try XCTUnwrap(ipv4Range("198.19.0.0/16"))
        let oldRouter = try XCTUnwrap(ipv4Range("198.18.0.0/15"))
        XCTAssertFalse(disjoint(oldOurs, oldRouter), "метод не видит пересечение F-1")
    }

    /// P-14: адрес tun в тюрьме не должен попадать ни в наш fakeip-пул, ни в
    /// fake-IP роутера — иначе чужой fake-адрес упрётся в наш собственный tun
    func testPrisonTUNOutsideFakePools() throws {
        let prison = try XCTUnwrap(ipv4Range(ConfigBuilder.prisonTUN))
        for cidr in [ConfigBuilder.routerFakeIPCIDR, ConfigBuilder.fakeipV4Range] {
            let pool = try XCTUnwrap(ipv4Range(cidr))
            XCTAssertTrue(disjoint(prison, pool), "\(ConfigBuilder.prisonTUN) попадает в \(cidr)")
        }
    }

    /// P-14: локальные имена — напрямую и до правил приложений: с
    /// sniff_override_destination назначение становится доменом, и ip_cidr
    /// LAN на него не матчится
    func testLocalDomainNamesGoDirectBeforeAppRules() throws {
        let rules = routeRules(try root(try builder(apps: [chrome()])))
        let idx = rules.firstIndex {
            ($0["action"] as? String) == "route"
                && ($0["outbound"] as? String) == "direct"
                && ($0["domain_suffix"] as? [String]) == ConfigBuilder.lanDomainSuffixes
        }
        let appIdx = rules.firstIndex { ($0["outbound"] as? String) == "app-0" }
        guard let idx, let appIdx else {
            return XCTFail("нет правила локальных имён или правила приложения")
        }
        XCTAssertLessThan(idx, appIdx)
        XCTAssertTrue(ConfigBuilder.lanDomainSuffixes.contains("local"))
        XCTAssertTrue(ConfigBuilder.lanDomainSuffixes.contains("lan"))
        XCTAssertTrue(ConfigBuilder.lanDomainSuffixes.contains("home"))
        XCTAssertTrue(ConfigBuilder.lanDomainSuffixes.contains("loc"))
        XCTAssertTrue(ConfigBuilder.lanDomainSuffixes.contains("localhost"))
    }

    /// LAN-подсети (в т.ч. 192.168.0.0/16) — напрямую и до правил приложений:
    /// закреплённое приложение к роутеру/принтеру/NAS ходит в обход туннеля
    /// (живая проба 11.12: curl → 192.168.1.1:80, match[2] ip_cidr => direct)
    func testLANSubnetsGoDirectBeforeAppRules() throws {
        XCTAssertTrue(ConfigBuilder.lanCIDRs.contains("192.168.0.0/16"))
        let rules = routeRules(try root(try builder(apps: [chrome()])))
        let idx = rules.firstIndex {
            ($0["action"] as? String) == "route"
                && ($0["outbound"] as? String) == "direct"
                && ($0["ip_cidr"] as? [String]) == ConfigBuilder.lanCIDRs
        }
        let appIdx = rules.firstIndex { ($0["outbound"] as? String) == "app-0" }
        guard let idx, let appIdx else {
            return XCTFail("нет правила LAN-подсетей или правила приложения")
        }
        XCTAssertLessThan(idx, appIdx)
    }

    /// Стор fakeip переживает рестарт ядра (иначе «missing fakeip record»)
    func testFakeIPStorePersistedInCacheFile() throws {
        let exp = try root(try builder())["experimental"] as! [String: Any]
        let cache = exp["cache_file"] as? [String: Any]
        XCTAssertEqual(cache?["enabled"] as? Bool, true)
        XCTAssertEqual(cache?["path"] as? String, Paths.fakeipCache)
        XCTAssertEqual(cache?["store_fakeip"] as? Bool, true)
    }
}
