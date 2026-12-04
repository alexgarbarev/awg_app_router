import XCTest
@testable import AWGAppRouterKit

/// P-0 (прогон №11): системный резолвер из LAN обходит tun connected-маршрутом,
/// поэтому hijack-dns и dns-роли его не видят — контракт «DNS приложения через
/// туннель» молча не выполнялся на любой сети с LAN-резолвером. Лечение:
/// host-route резолверов в tun; план и парсинг — чистые функции Kit.
final class DNSRoutePlanTests: XCTestCase {

    // MARK: парсинг scutil --dns

    func testResolversParsesNameserverLines() {
        let text = """
        DNS configuration

        resolver #1
          nameserver[0] : 192.168.1.1
          if_index : 13 (en8)
          flags    : Request A records
          reach    : 0x00020002 (Reachable,Directly Reachable Address)

        resolver #2
          domain   : local
          options  : mdns
          timeout  : 5
          flags    : Request A records
          reach    : 0x00000000 (Not Reachable)
          order    : 300000

        resolver #3
          nameserver[0] : 10.0.0.2
          nameserver[1] : 2001:db8::53
          flags    : Request A records
        """
        // Г-3: только ПЕРВЫЙ resolver-блок (дефолтный набор машины);
        // scoped-блоки и резолверы чужих VPN не берём — split-horizon цел
        XCTAssertEqual(DNSRoutePlan.resolvers(scutilText: text), ["192.168.1.1"])
    }

    func testResolversStopsAtSecondBlock() {
        let text = """
        resolver #1
          nameserver[0] : 192.168.1.1
        resolver #2
          nameserver[0] : 10.9.9.9
        """
        XCTAssertEqual(DNSRoutePlan.resolvers(scutilText: text), ["192.168.1.1"])
    }

    func testResolversIgnoresGarbageAndDuplicates() {
        let text = """
        resolver #1
          nameserver[0] : 192.168.1.1
          nameserver[1] : 192.168.1.1
          nameserver[2] : not-an-ip
          nameserver[3] :
        resolver #2
          nameserver[0] : 192.168.1.1
        """
        XCTAssertEqual(DNSRoutePlan.resolvers(scutilText: text), ["192.168.1.1"])
    }

    func testResolversEmptyText() {
        XCTAssertEqual(DNSRoutePlan.resolvers(scutilText: ""), [])
    }

    // MARK: план маршрутов

    func testPlanTagsTunAndKeepsOrder() {
        let plan = DNSRoutePlan.plan(resolvers: ["192.168.1.1", "10.0.0.2"],
                                     endpoints: [], tun: "utun4")
        XCTAssertEqual(plan, [ResolverRoute(ip: "192.168.1.1", tun: "utun4"),
                              ResolverRoute(ip: "10.0.0.2", tun: "utun4")])
    }

    func testPlanSkipsWGEndpoints() {
        // петля: host-route на эндпоинт WG увёл бы рукопожатие в tun
        let plan = DNSRoutePlan.plan(resolvers: ["203.0.113.7", "192.168.1.1"],
                                     endpoints: ["203.0.113.7"], tun: "utun4")
        XCTAssertEqual(plan, [ResolverRoute(ip: "192.168.1.1", tun: "utun4")])
    }

    func testPlanSkipsLoopbackAndLinkLocal() {
        let plan = DNSRoutePlan.plan(resolvers: ["127.0.0.1", "::1",
                                                 "169.254.1.1", "fe80::1",
                                                 "192.168.1.1"],
                                     endpoints: [], tun: "utun4")
        XCTAssertEqual(plan, [ResolverRoute(ip: "192.168.1.1", tun: "utun4")])
    }

    func testPlanSkipsInvalidLiterals() {
        let plan = DNSRoutePlan.plan(resolvers: ["router.local", "", "999.1.1.1"],
                                     endpoints: [], tun: "utun4")
        XCTAssertEqual(plan, [])
    }

    func testPlanSkipsIPv6Resolvers() {
        // Г-4: v6-резолверы не берём, пока box-сторона AAAA-в-tun не проверена
        let plan = DNSRoutePlan.plan(resolvers: ["2001:db8::53", "192.168.1.1"],
                                     endpoints: [], tun: "utun4")
        XCTAssertEqual(plan, [ResolverRoute(ip: "192.168.1.1", tun: "utun4")])
    }

    func testPlanNormalizesEndpointComparison() {
        // Г-7: 4-в-6 и сжатые формы эндпоинта не должны проскочить в план
        let plan = DNSRoutePlan.plan(resolvers: ["192.168.1.1"],
                                     endpoints: ["::ffff:192.168.1.1"], tun: "utun4")
        XCTAssertEqual(plan, [])
    }

    func testDiffDetectsTunRename() {
        // Г-2: переименование tun при живом applied — это изменение
        let applied = [ResolverRoute(ip: "192.168.1.1", tun: "utun4")]
        let plan = [ResolverRoute(ip: "192.168.1.1", tun: "utun5")]
        let d = DNSRoutePlan.diff(applied: applied, plan: plan)
        XCTAssertEqual(d.remove, applied)
        XCTAssertEqual(d.add, plan)
    }

    func testDiffSteadyStateIsEmpty() {
        let applied = [ResolverRoute(ip: "192.168.1.1", tun: "utun5")]
        let d = DNSRoutePlan.diff(applied: applied, plan: applied)
        XCTAssertEqual(d.remove, [])
        XCTAssertEqual(d.add, [])
    }

    func testDiffResolverChange() {
        let applied = [ResolverRoute(ip: "192.168.1.1", tun: "utun5")]
        let plan = [ResolverRoute(ip: "192.168.1.254", tun: "utun5")]
        let d = DNSRoutePlan.diff(applied: applied, plan: plan)
        XCTAssertEqual(d.remove, applied)
        XCTAssertEqual(d.add, plan)
    }

    func testRoutableLiteralTight() {
        // Г-15: multicast/broadcast/«эта сеть»/4-в-6-loopback/весь fe80::/10
        for bad in ["0.0.0.0", "224.0.0.1", "255.255.255.255",
                    "::ffff:127.0.0.1", "febf::1", "fea0::1", "::1"] {
            XCTAssertFalse(DNSRoutePlan.isRoutableLiteral(bad), bad)
        }
        for good in ["192.168.1.1", "10.0.0.2", "2001:db8::53"] {
            XCTAssertTrue(DNSRoutePlan.isRoutableLiteral(good), good)
        }
    }

    func testPlanEmptyTunGivesNoRoutes() {
        // tun ещё не поднялся: вешать маршруты в никуда = чёрная дыра DNS
        XCTAssertEqual(DNSRoutePlan.plan(resolvers: ["192.168.1.1"],
                                         endpoints: [], tun: ""), [])
    }
}
