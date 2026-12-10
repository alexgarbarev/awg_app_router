import XCTest
@testable import AWGAppRouterKit

/// P-12: чистая часть перехвата DNS — какие правила pf уводят DNS
/// mDNSResponder в наш tun и как разобрать глобальный резолвер из
/// `scutil --dns`. Правило-победитель снято с живой пробы 10.12:
/// `pass out quick on en8 route-to (utun4 10.8.1.13) proto { udp, tcp } from any
/// to 192.168.1.1 port 53 user _mdnsresponder` (github.com → 198.19.0.12, curl 200).
final class DNSRedirectPlanTests: XCTestCase {

    private let rule = "pass out quick on en8 route-to (utun4 10.8.1.13) "
        + "proto { udp, tcp } from any to 192.168.1.1 port 53 user _mdnsresponder"

    // MARK: - правила

    func testRuleMatchesLiveProbe() {
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "en8", tun: "utun4",
                                             tunAddress: "10.8.1.13",
                                             resolvers: ["192.168.1.1"]),
                       [rule])
        XCTAssertEqual(DNSRedirectPlan.resolverUser, "_mdnsresponder")
    }

    func testRulePerResolverAndDedup() {
        let out = DNSRedirectPlan.rules(primary: "en0", tun: "utun7",
                                        tunAddress: "10.8.0.2",
                                        resolvers: ["192.168.1.1", "8.8.8.8", "192.168.1.1"])
        XCTAssertEqual(out.count, 2)
        XCTAssertTrue(out[0].hasPrefix("pass out quick on en0 route-to (utun7 10.8.0.2) "))
        XCTAssertTrue(out[0].hasSuffix("to 192.168.1.1 port 53 user _mdnsresponder"))
        XCTAssertTrue(out[1].hasSuffix("to 8.8.8.8 port 53 user _mdnsresponder"))
    }

    func testSkipsUnroutableAndV6Resolvers() {
        // v6-резолверы не трогаем: у tun нет IPv6-адреса (тот же запрет, что в P-0)
        let out = DNSRedirectPlan.rules(primary: "en8", tun: "utun4",
                                        tunAddress: "10.8.1.13",
                                        resolvers: ["fe80::1", "2001:4860:4860::8888",
                                                    "127.0.0.1", "169.254.1.1",
                                                    "0.0.0.0", "224.0.0.1",
                                                    "255.255.255.255", "роутер", "",
                                                    "192.168.1.1"])
        XCTAssertEqual(out, [rule])
    }

    func testEmptyInputsMeanNoIntercept() {
        // нет tun/адреса/интерфейса/резолверов — демон ничего не грузит
        // и оставляет системный DNS как есть
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "", tun: "utun4",
                                             tunAddress: "10.8.1.13",
                                             resolvers: ["192.168.1.1"]), [])
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "en8", tun: "",
                                             tunAddress: "10.8.1.13",
                                             resolvers: ["192.168.1.1"]), [])
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "en8", tun: "utun4",
                                             tunAddress: "",
                                             resolvers: ["192.168.1.1"]), [])
        XCTAssertEqual(DNSRedirectPlan.rules(primary: "en8", tun: "utun4",
                                             tunAddress: "10.8.1.13",
                                             resolvers: []), [])
    }

    // MARK: - разбор scutil --dns

    private let live = """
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
      order    : 300000
    """

    func testGlobalResolverFromLiveOutput() {
        let g = DNSRedirectPlan.globalResolver(scutilText: live)
        XCTAssertEqual(g.resolvers, ["192.168.1.1"])
        XCTAssertEqual(g.interface, "en8")
    }

    func testOnlyFirstBlockIsRead() {
        // второй блок (mdns/доменный) адресных резолверов не несёт — как и в P-0
        let text = """
        resolver #1
          nameserver[0] : 192.168.1.1
          nameserver[1] : 1.1.1.1
          if_index : 13 (en8)
        resolver #2
          nameserver[0] : 9.9.9.9
          if_index : 14 (en9)
        """
        let g = DNSRedirectPlan.globalResolver(scutilText: text)
        XCTAssertEqual(g.resolvers, ["192.168.1.1", "1.1.1.1"])
        XCTAssertEqual(g.interface, "en8")
    }

    func testNoInterfaceMeansNoIntercept() {
        // без if_index сокет резолвера не привязан к известному интерфейсу —
        // правило строить не на чем (демон не применяет перехват)
        let g = DNSRedirectPlan.globalResolver(scutilText: """
        resolver #1
          nameserver[0] : 192.168.1.1
          flags    : Request A records
        """)
        XCTAssertEqual(g.resolvers, ["192.168.1.1"])
        XCTAssertNil(g.interface)
    }

    func testJunkAndEmptyText() {
        let empty = DNSRedirectPlan.globalResolver(scutilText: "")
        XCTAssertTrue(empty.resolvers.isEmpty)
        XCTAssertNil(empty.interface)
        // мусор в nameserver[] и битый if_index не роняют разбор
        let g = DNSRedirectPlan.globalResolver(scutilText: """
        resolver #1
          nameserver[0] : не-адрес
          nameserver[1] : 127.0.0.1
          nameserver[2] : 192.168.1.1
          if_index : 13 en8
        """)
        XCTAssertEqual(g.resolvers, ["192.168.1.1"])
        XCTAssertNil(g.interface)
    }

    func testResolversDeduplicated() {
        let g = DNSRedirectPlan.globalResolver(scutilText: """
        resolver #1
          nameserver[0] : 192.168.1.1
          nameserver[1] : 192.168.1.1
          if_index : 13 (en8)
        """)
        XCTAssertEqual(g.resolvers, ["192.168.1.1"])
    }
}
